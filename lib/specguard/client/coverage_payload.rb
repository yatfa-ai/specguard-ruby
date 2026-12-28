# frozen_string_literal: true

require "json"

require_relative "../client"
require_relative "path_root"

module SpecGuard
  module Client
    # Turns a CI-produced SimpleCov `coverage.json` into the body of
    # `POST /api/v1/coverage` — a translation and nothing more. The gem never
    # measures, merges or filters coverage; it re-expresses what CI wrote in the
    # one shape the platform's validator (`CoverageIngest::Payload`) accepts.
    #
    # == What a verbatim pipe would get wrong, and what is done about each
    #
    #   * SimpleCov's JSON formatter keys the `coverage` map by ABSOLUTE path.
    #     The platform refuses absolute paths, so each key is re-expressed
    #     relative to the path root ({PathRoot}, the same root the formatter's
    #     own row paths use). A file outside that root has no repo-relative
    #     spelling: it is skipped and counted, never shipped absolute.
    #   * A line excluded by a `# :nocov:` marker is the STRING `"ignored"`.
    #     The platform's `lines` entries are null or an integer, and a skipped
    #     line is not a relevant line there, so it becomes `null` — lossless.
    #   * `branches` is passed through only as an array. SimpleCov omits the key
    #     for a file with no branch data, and the platform stores NULL columns
    #     for that; a `null` there is refused by the platform, so the key is
    #     simply left off whenever the input did not carry an array.
    #
    # == What is refused outright ({Unusable})
    #
    # SimpleCov's other artefact, `.resultset.json`, is a different document:
    # one top-level object per command name wrapping the report, with
    # `branches` as an OBJECT keyed by merge-internal strings (or a bare line
    # array per file in the legacy form). Translating it would mean guessing at
    # data the platform deliberately does not accept, so the file is named for
    # what it is and nothing is sent.
    class CoveragePayload
      # The file cannot be turned into a coverage report at all. Always a
      # statement about the INPUT, never about the platform.
      class Unusable < Error; end

      # Where the string SimpleCov writes for a `:nocov:` line becomes null.
      IGNORED_LINE = "ignored"

      # @return [Hash] `{commit_sha:, ci_run_id:?, coverage:}`
      attr_reader :body
      # @return [Integer] files named by the input that lie outside the path
      #   root (or climb out of it) and were therefore left out of {#body}
      attr_reader :skipped

      # @param text [String] the contents of the `coverage.json`
      # @param commit_sha [String]
      # @param ci_run_id [String, nil] omitted from the body when nil
      # @param cwd [String] where the suite ran; absolute keys are made
      #   relative to {PathRoot.resolve} of it
      # @raise [Unusable]
      def initialize(text, commit_sha:, ci_run_id:, cwd:)
        @commit_sha = commit_sha
        @ci_run_id = ci_run_id
        @cwd = cwd
        @skipped = 0
        @body = build(parse(text))
      end

      private

      def parse(text)
        parsed = JSON.parse(text)
        raise Unusable, "the file is #{parsed.class} JSON, and a SimpleCov coverage.json is an object" unless
          parsed.is_a?(Hash)

        parsed
      rescue JSON::ParserError => e
        raise Unusable, "the file is not valid JSON (#{e.message.lines.first.to_s.strip})"
      end

      def build(document)
        files = coverage_map(document)

        coverage = {}
        files.each do |path, content|
          relative = repo_relative(path)
          if relative.nil?
            @skipped += 1
            next
          end

          coverage[relative] = translate(path, content)
        end

        if coverage.empty? && !files.empty?
          raise Unusable, "none of the #{files.length} files in the report lies under the path root " \
                          "#{roots.first} — nothing to send"
        end

        body = { "commit_sha" => @commit_sha }
        body["ci_run_id"] = @ci_run_id unless @ci_run_id.nil?
        body["coverage"] = coverage
        body
      end

      # The `coverage` object of the formatter's document. Anything else is
      # named: a `.resultset.json` (a command-name object whose value carries
      # the map) gets its own sentence, because it is the likeliest wrong file.
      def coverage_map(document)
        map = document["coverage"]
        return map if map.is_a?(Hash)

        if document.values.any? { |value| value.is_a?(Hash) && value["coverage"].is_a?(Hash) }
          raise Unusable, "this looks like SimpleCov's .resultset.json, not the coverage.json the JSON " \
                          "formatter writes — point specguard-coverage at coverage/coverage.json"
        end

        raise Unusable, "the file has no `coverage` object — it is not a SimpleCov coverage.json"
      end

      def translate(path, content)
        unless content.is_a?(Hash)
          raise Unusable, "#{path}: the entry is #{content.class}, not an object with `lines` — this is " \
                          "SimpleCov's legacy .resultset.json form, not the coverage.json the JSON " \
                          "formatter writes"
        end

        file = {}
        # A `lines` that is not an array is passed through untouched: the
        # platform names it ("lines is required and must be an array …"), and
        # that is a refusal about the content, which is exit 1's job.
        if content.key?("lines")
          lines = content["lines"]
          file["lines"] = lines.is_a?(Array) ? lines.map { |entry| line(entry) } : lines
        end

        branches = content["branches"]
        if branches.is_a?(Hash)
          raise Unusable, "#{path}: `branches` is an object — this is SimpleCov's .resultset.json form, not " \
                          "the coverage.json the JSON formatter writes (an array of branch objects)"
        end
        file["branches"] = branches if branches.is_a?(Array)

        file
      end

      def line(entry)
        entry == IGNORED_LINE ? nil : entry
      end

      # The path root in the spelling of the working directory, then its real
      # path: SimpleCov may spell a key through either (a symlinked tmpdir is
      # the usual cause), and both name the same tree.
      def roots
        @roots ||= begin
          root = PathRoot.resolve(@cwd)
          [root, PathRoot.real_path(root)].uniq
        end
      end

      # @return [String, nil] nil when the path has no repo-relative spelling
      def repo_relative(path)
        return nil unless path.is_a?(String) && !path.empty?

        if path.start_with?("/")
          root = roots.find { |candidate| path.start_with?("#{candidate.chomp('/')}/") }
          return nil if root.nil?

          return path.delete_prefix("#{root.chomp('/')}/")
        end

        rebased = PathRoot.rebase(path, root: roots.first, prefix: PathRoot.prefix(@cwd, roots.first))
        return nil if rebased.start_with?("/") || rebased.split("/").include?("..")

        rebased
      end
    end
  end
end
