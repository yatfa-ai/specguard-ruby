# frozen_string_literal: true

require "optparse"

require_relative "../client"
require_relative "coverage_payload"
require_relative "transport"

module SpecGuard
  module Client
    # `specguard-coverage` — forward a CI-produced SimpleCov `coverage.json` to
    # `POST /api/v1/coverage`, so the platform can fold line and branch
    # coverage into the run it already holds.
    #
    # Forwarding only. The gem produces no coverage; the RSpec formatter and the
    # Minitest reporter never call this; nothing is sent unless this command is
    # run. Run it AFTER the suite's ingest has landed: a coverage report
    # attaches to a run that already exists and the platform answers 404, never
    # creating one, when it finds none for the commit (and `ci_run_id`, when the
    # CI provider names one) this command reads from the same {Configuration}
    # the formatter uses.
    #
    # == Exit codes — {IngestCLI}'s contract, over one delivery
    #
    #   0  the platform accepted the report (202)
    #   1  the platform refused the report's content (400), reasons rendered —
    #      except a 400 with `reason: "repository_required"`, a setup refusal
    #      (an agent key reaching several repositories, none named), which is 2
    #   2  this tool could not do its job: bad usage, no endpoint / key / commit
    #      configured, a file it could not read or that is not a coverage.json,
    #      or a delivery that never got a verdict about the content — a 401,
    #      404, 429, 5xx, a 400 `repository_required` or a connection that failed
    #
    # {#run} returns one of those and never raises.
    class CoverageCLI
      BANNER = "Usage: specguard-coverage [options] [<coverage.json>]"
      DEFAULT_PATH = "coverage/coverage.json"

      DESCRIPTION = <<~TEXT.freeze
        Forwards a CI-produced SimpleCov coverage.json (default #{DEFAULT_PATH}) to
        SpecGuard, which attaches it to the run you already ingested for the same
        commit. Run it after the suite's own delivery, not before — a report with
        no ingested run to attach to is a 404.

        Files are re-expressed relative to the repository root; a file outside it
        is skipped and counted on stderr, never sent. Lines SimpleCov marked
        "ignored" are sent as null. SimpleCov's .resultset.json is not accepted.

        Needs SPECGUARD_ENDPOINT and SPECGUARD_API_KEY, and the commit — from your CI provider or git, or
        SPECGUARD_COMMIT_SHA — exactly as the formatter does. A key that reaches one
        repository needs no SPECGUARD_REPOSITORY_ID; one that reaches several: set
        it to owner/name (as the server's error lists them) or the numeric id.

        Exit codes: 0 accepted; 1 the platform refused the report's content
        (HTTP 400, except reason repository_required, which is a setup problem);
        2 this tool could not do its job (misuse, an unusable file, no
        configuration, or a delivery that got no verdict on the content).
      TEXT

      EXIT_OK = 0
      EXIT_REFUSED = 1
      EXIT_MISUSE = 2

      # How long a platform sentence may be before it is cut — `Result`'s own
      # ceiling, so a hostile body cannot flood a CI log.
      MAX_MESSAGE_LENGTH = Transport::MAX_REASONS_LENGTH

      # @param cwd [String] where the suite ran, which the report's absolute
      #   paths are made relative to (via {PathRoot})
      def initialize(stdout: $stdout, stderr: $stderr, env: ENV, cwd: Dir.pwd)
        @stdout = stdout
        @stderr = stderr
        @env = env
        @cwd = cwd
      end

      # @param argv [Array<String>]
      # @return [Integer] 0, 1 or 2 — never anything else, and never by letting
      #   an exception reach the shell
      def run(argv)
        path = parse_options(argv)
        return EXIT_OK if path.nil? # --help / --version already printed

        configuration = Configuration.new(env: @env)
        transport = build_transport(configuration)
        payload = build_payload(path, configuration)
        warn_skipped(payload.skipped)

        deliver(transport, payload.body)
      rescue Errno::EPIPE
        # The reader of our output went away; the verdict is not ours to change
        # and there is nobody to tell.
        EXIT_MISUSE
      rescue UsageError, CoveragePayload::Unusable => e
        @stderr.puts "specguard-coverage: error: #{e.message}"
        EXIT_MISUSE
      rescue ScriptError, StandardError => e
        @stderr.puts "specguard-coverage: internal error: #{e.class}: #{e.message}"
        EXIT_MISUSE
      end

      private

      # @return [String, nil] the file to forward, nil when --help/--version
      #   was answered instead
      def parse_options(argv)
        parser = OptionParser.new do |o|
          o.banner = BANNER
          o.separator ""
          o.separator DESCRIPTION
          o.separator ""
          o.separator "Options:"
          o.on("-v", "--version", "Print the version and exit") do
            @stdout.puts "specguard-ruby #{VERSION}"
            return nil
          end
          o.on("-h", "--help", "Print this help and exit") do
            @stdout.puts o
            return nil
          end
        end

        files = parser.parse(argv)
        raise UsageError, "one file at a time, got #{files.length}: #{files.join(', ')}" if files.length > 1

        files.first || DEFAULT_PATH
      rescue OptionParser::ParseError => e
        raise UsageError, e.message
      end

      def build_transport(configuration)
        raise UsageError, "no endpoint is configured (set SPECGUARD_ENDPOINT)" if blank?(configuration.endpoint)
        raise UsageError, "no API key is configured (set SPECGUARD_API_KEY)" if blank?(configuration.api_key)

        transport = Transport.from_configuration(configuration)
        # Asked once, here: a malformed endpoint or repository id is a
        # configuration problem, and `Transport#deliver_coverage` would
        # otherwise report it as a delivery failure.
        transport.coverage_uri
        transport
      rescue ArgumentError => e
        raise UsageError, e.message
      end

      def build_payload(path, configuration)
        if blank?(configuration.commit_sha)
          raise UsageError, "no commit is known — set SPECGUARD_COMMIT_SHA, or run inside a git checkout"
        end

        CoveragePayload.new(read(path), commit_sha: configuration.commit_sha.to_s.strip,
                                        ci_run_id: blank?(configuration.run_id) ? nil : configuration.run_id.to_s,
                                        cwd: @cwd)
      end

      def read(given)
        # Against the directory the suite ran in, which is the process's own
        # in production; injectable so a spec need not `chdir`.
        path = File.expand_path(given, @cwd)
        raise UsageError, "no such file: #{given} — SimpleCov's JSON formatter writes #{DEFAULT_PATH}" unless
          File.exist?(path)
        raise UsageError, "#{given} is a directory, not a coverage.json" if File.directory?(path)

        File.read(path)
      rescue SystemCallError => e
        raise UsageError, "could not read #{given}: #{e.message}"
      end

      def warn_skipped(count)
        return if count.zero?

        @stderr.puts "specguard-coverage: skipped #{count} #{count == 1 ? 'file' : 'files'} outside the " \
                     "repository root — not sent"
      end

      def deliver(transport, body)
        result = transport.deliver_coverage(body)

        if result.success?
          @stdout.puts accepted_line(result.body, body["coverage"].length)
          return EXIT_OK
        end

        @stderr.puts "specguard-coverage: #{failure_line(result)}"
        # The platform's 400 is the only answer that is about the report; the
        # rest — a key, a missing run, a limit, an outage, no connection — leave
        # the job undone and are not a verdict on anybody's coverage.
        # The one 400 that is not about the report — `reason: "repository_required"`,
        # an agent key reaching several repositories with none named — is a setup
        # problem and exits 2 like the rest.
        result.outcome == :rejected && result.code == 400 && !result.setup_refusal? ? EXIT_REFUSED : EXIT_MISUSE
      end

      def accepted_line(stored, sent)
        return "specguard-coverage: delivered coverage for #{sent} #{sent == 1 ? 'file' : 'files'}" unless
          stored.is_a?(Hash) && stored["files"].is_a?(Integer)

        parts = ["#{stored['files']} #{stored['files'] == 1 ? 'file' : 'files'}",
                 "#{stored['lines_covered']}/#{stored['lines_relevant']} lines covered"]
        parts << "#{stored['branches_covered']}/#{stored['branches_total']} branches covered" unless
          stored["branches_total"].nil?
        run = stored["test_run_id"].nil? ? "" : " for run #{stored['test_run_id']}"
        repository = flatten_line(stored["repository"])
        to = repository.empty? ? "" : " to #{repository}"
        "specguard-coverage: delivered coverage#{to}#{run}: #{parts.join(', ')}"
      end

      # One line, no control characters, bounded — the way every platform-supplied
      # string is printed. A non-String is nothing to print.
      def flatten_line(value)
        Transport::Result.flatten_line(value)
      end

      # `Result#reason` for everything but a 404. Its 404 sentence says "no
      # ingest endpoint at that URL", which is the wrong thing to tell someone
      # whose endpoint is fine and whose run simply has not been ingested yet —
      # the platform's own message says so, and is printed instead.
      def failure_line(result)
        return result.reason unless result.outcome == :rejected && result.code == 404

        message = Array(result.reasons).first
        message = flatten_line(message.to_s)
        if message.empty?
          message = "no ingested run matches this coverage report (or no coverage endpoint at that URL) — " \
                    "ingest the run first, then check SPECGUARD_ENDPOINT"
        end
        "HTTP 404 — #{message}"
      end

      def blank?(value)
        value.nil? || value.to_s.strip.empty?
      end
    end
  end
end
