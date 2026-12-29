# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"

require "specguard/client/coverage_cli"

require_relative "../../support/stub_ingest_endpoint"

# `specguard-coverage`, against a real socket — the reasoning of
# `ingest_cli_spec.rb` applies unchanged: the thing under test is what reaches
# the wire, and a `Net::HTTP` double cannot see a wrong path, a missing Bearer
# header or a body that inflates to something other than what was built.
#
# The body is checked against the form `CoverageIngest::Payload` accepts (its
# class comment is the contract): `coverage` keyed by repo-relative path, each
# file `{lines: [null|int], branches?: [{coverage: int, …}]}`.
RSpec.describe SpecGuard::Client::CoverageCLI do
  subject(:cli) { described_class.new(stdout: stdout, stderr: stderr, env: env, cwd: @root) }

  let(:stdout) { StringIO.new }
  let(:stderr) { StringIO.new }
  let(:endpoint) { nil }
  let(:sha) { "0d4a1f2c9b8e7d6a5f4c3b2a1908f7e6d5c4b3a2" }
  let(:extra_env) { {} }
  let(:env) do
    { "SPECGUARD_ENDPOINT" => endpoint, "SPECGUARD_API_KEY" => "sgk_abc123", "SPECGUARD_TIMEOUT" => "5",
      "SPECGUARD_COMMIT_SHA" => sha }.merge(extra_env).compact
  end

  def out = stdout.string
  def err = stderr.string

  around do |example|
    Dir.mktmpdir("specguard-coverage-cli") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  # The fixture with its `__ROOT__` placeholder pointed at this example's root,
  # written where SimpleCov would write it.
  def coverage_file(name = "simplecov_coverage.json")
    path = File.join(@root, "coverage", "coverage.json")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, File.read(fixture_path(File.join("coverage", name))).gsub("__ROOT__", @root))
    path
  end

  def run_against(server, argv = [coverage_file], extra: {})
    described_class.new(stdout: stdout, stderr: stderr, cwd: @root,
                        env: env.merge("SPECGUARD_ENDPOINT" => server.endpoint).merge(extra)).run(argv)
  end

  def dead_endpoint
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    "http://127.0.0.1:#{port}"
  end

  let(:accepted) do
    '{"test_run_id":"9","coverage_report_id":"3","files":2,"lines_relevant":6,"lines_covered":4,' \
      '"branches_total":2,"branches_covered":1}'
  end

  describe "0 — accepted" do
    # @intent: { entity: "specguard-coverage", action: "forward a SimpleCov coverage.json", behavior: "the body posted has repo-relative keys, null for the ignored line, and branches only on the file that had them", layer: "unit" }
    it "posts repo-relative keys, null for the ignored line and branches only where the file had them" do
      StubIngestEndpoint.run(body: accepted) do |server|
        expect(run_against(server)).to eq(0)

        request = server.requests.fetch(0)
        expect(request.verb).to eq("POST")
        expect(request.path).to eq("/api/v1/coverage")
        expect(request.headers["authorization"]).to eq("Bearer sgk_abc123")
        expect(request.json).to eq(
          "commit_sha" => sha,
          "coverage" => {
            "app/models/user.rb" => {
              "lines" => [nil, 1, 0, nil, 3, nil],
              "branches" => [
                { "type" => "if", "start_line" => 3, "end_line" => 5, "coverage" => 1 },
                { "type" => "else", "start_line" => 3, "end_line" => 5, "coverage" => 0 }
              ]
            },
            "lib/util.rb" => { "lines" => [1, 1, nil] }
          }
        )
      end
    end

    # @intent: { entity: "specguard-coverage", action: "report the stored totals", behavior: "a 202 prints the run and the stored line and branch totals on stdout, leaving stderr to the skipped-file count alone", layer: "unit" }
    it "prints the stored totals the platform answered with" do
      StubIngestEndpoint.run(body: accepted) do |server|
        run_against(server)
      end

      expect(out).to eq("specguard-coverage: delivered coverage for run 9: 2 files, 4/6 lines covered, 1/2 branches covered\n")
      expect(err).to eq("specguard-coverage: skipped 1 file outside the repository root — not sent\n")
    end

    # @intent: { entity: "specguard-coverage", action: "omit branch totals", behavior: "a 202 whose branch totals are null prints no branch clause", layer: "unit" }
    it "prints no branch clause when the platform stored no branch data" do
      body = '{"test_run_id":"9","files":1,"lines_relevant":2,"lines_covered":1,"branches_total":null,"branches_covered":null}'

      StubIngestEndpoint.run(body: body) { |server| run_against(server) }

      expect(out).to eq("specguard-coverage: delivered coverage for run 9: 1 file, 1/2 lines covered\n")
    end

    # @intent: { entity: "specguard-coverage", action: "name the repository", behavior: "a 202 carrying repository and test_run_id prints delivered coverage to the repository for the run", layer: "unit" }
    it "names the repository the report was stored on" do
      body = '{"repository":"acme/shop","test_run_id":"9","files":2,"lines_relevant":6,"lines_covered":4,"branches_total":2,"branches_covered":1}'

      StubIngestEndpoint.run(body: body) { |server| run_against(server) }

      expect(out).to eq("specguard-coverage: delivered coverage to acme/shop for run 9: 2 files, 4/6 lines covered, 1/2 branches covered\n")
    end

    # @intent: { entity: "specguard-coverage", action: "name the repository", behavior: "a 202 with a repository but no test_run_id prints the repository and no run clause", layer: "unit" }
    it "prints no run clause when the 202 names a repository but no run" do
      body = '{"repository":"acme/shop","files":1,"lines_relevant":2,"lines_covered":1,"branches_total":null,"branches_covered":null}'

      StubIngestEndpoint.run(body: body) { |server| run_against(server) }

      expect(out).to eq("specguard-coverage: delivered coverage to acme/shop: 1 file, 1/2 lines covered\n")
    end

    # @intent: { entity: "specguard-coverage", action: "name the repository", behavior: "a repository value with control characters or newlines prints on one line", layer: "unit" }
    it "flattens control characters in the repository onto one line" do
      body = '{"repository":"acme/\\nshop\\u0007\\t x","test_run_id":"9","files":1,"lines_relevant":2,"lines_covered":1,"branches_total":null}'

      StubIngestEndpoint.run(body: body) { |server| run_against(server) }

      expect(out).to eq("specguard-coverage: delivered coverage to acme/ shop x for run 9: 1 file, 1/2 lines covered\n")
    end

    ['""', '"  "', "42", "null", '["a/b"]'].each do |value|
      # @intent: { entity: "specguard-coverage", action: "ignore an unusable repository", behavior: "a blank or non-String repository leaves the success line exactly as without one", layer: "unit" }
      it "prints the plain line, exit 0 and only the skip note on stderr when repository is #{value}" do
        body = %({"repository":#{value},"test_run_id":"9","files":1,"lines_relevant":2,"lines_covered":1,"branches_total":null})
        status = nil

        StubIngestEndpoint.run(body: body) { |server| status = run_against(server) }

        expect(status).to eq(0)
        expect(out).to eq("specguard-coverage: delivered coverage for run 9: 1 file, 1/2 lines covered\n")
        expect(err).to eq("specguard-coverage: skipped 1 file outside the repository root — not sent\n")
      end
    end

    # @intent: { entity: "specguard-coverage", action: "bound the repository", behavior: "an over-long repository is cut to the message bound with an ellipsis", layer: "unit" }
    it "truncates an over-long repository to the message bound" do
      limit = described_class::MAX_MESSAGE_LENGTH
      body = %({"repository":"#{"a" * (limit + 50)}","test_run_id":"9","files":1,"lines_relevant":2,"lines_covered":1,"branches_total":null})

      StubIngestEndpoint.run(body: body) { |server| run_against(server) }

      expect(out).to eq("specguard-coverage: delivered coverage to #{"a" * (limit - 1)}… for run 9: 1 file, 1/2 lines covered\n")
    end

    # @intent: { entity: "specguard-coverage", action: "count skipped files", behavior: "a file outside the path root is counted on stderr and absent from the body, and the run still exits 0", layer: "unit" }
    it "counts the file outside the root on stderr, never shipping it, and still exits 0" do
      StubIngestEndpoint.run(body: accepted) do |server|
        expect(run_against(server)).to eq(0)

        expect(server.requests.fetch(0).decoded_body).not_to include("vendored.rb")
      end

      expect(err).to eq("specguard-coverage: skipped 1 file outside the repository root — not sent\n")
    end

    # @intent: { entity: "specguard-coverage", action: "name the run", behavior: "the CI run id the formatter would send rides along as ci_run_id", layer: "unit" }
    it "sends the configured run id as ci_run_id, like the formatter" do
      StubIngestEndpoint.run(body: accepted) do |server|
        run_against(server, extra: { "SPECGUARD_RUN_ID" => "17442" })

        expect(server.requests.fetch(0).json).to include("ci_run_id" => "17442")
      end
    end

    # @intent: { entity: "specguard-coverage", action: "default the file", behavior: "with no argument the command reads coverage/coverage.json under the working directory", layer: "unit" }
    it "reads coverage/coverage.json when no file is named" do
      coverage_file

      StubIngestEndpoint.run(body: accepted) do |server|
        expect(run_against(server, [])).to eq(0)
        expect(server.requests.length).to eq(1)
      end
    end

    # @intent: { entity: "specguard-coverage", action: "scope to a repository", behavior: "with a repository id configured the report goes to the repository-scoped coverage route", layer: "unit" }
    it "posts to the repository-scoped route when SPECGUARD_REPOSITORY_ID is set (an sga_ key)" do
      StubIngestEndpoint.run(body: accepted) do |server|
        code = run_against(server, extra: { "SPECGUARD_API_KEY" => "sga_agent", "SPECGUARD_REPOSITORY_ID" => "42" })

        expect(code).to eq(0)
        expect(server.requests.map(&:path)).to eq(["/api/v1/repositories/42/coverage"])
        expect(server.requests.fetch(0).headers["authorization"]).to eq("Bearer sga_agent")
      end
    end

    # @intent: { entity: "specguard-coverage", action: "scope to a repository", behavior: "an owner/name repository id goes to the percent-encoded repository-scoped coverage route", layer: "unit" }
    it "posts to the encoded scoped route when SPECGUARD_REPOSITORY_ID is owner/name" do
      StubIngestEndpoint.run(body: accepted) do |server|
        code = run_against(server, extra: { "SPECGUARD_API_KEY" => "sga_agent",
                                            "SPECGUARD_REPOSITORY_ID" => "acme/billing" })

        expect(code).to eq(0)
        expect(server.requests.map(&:path)).to eq(["/api/v1/repositories/acme%2Fbilling/coverage"])
      end
    end

    # @intent: { entity: "specguard-coverage", action: "forward only on request", behavior: "constructing the command sends nothing; a request is made only when run is called", layer: "unit" }
    it "sends nothing until it is run" do
      StubIngestEndpoint.run(body: accepted) do |server|
        described_class.new(stdout: stdout, stderr: stderr, cwd: @root,
                            env: env.merge("SPECGUARD_ENDPOINT" => server.endpoint))

        expect(server.requests).to be_empty
      end
    end
  end

  describe "1 — the platform refused the report's content" do
    # @intent: { entity: "specguard-coverage", action: "report a refused report", behavior: "a 400 exits 1 and renders the first platform reasons with an and-N-more tail", layer: "unit" }
    it "exits 1 and renders the platform's first reasons, capped" do
      details = (1..5).map { |i| "coverage[f#{i}.rb].lines[0]: must be null or a non-negative integer hit count" }
      body = JSON.generate("error" => "bad_request", "message" => details.first, "details" => details)

      StubIngestEndpoint.run(status: 400, body: body) do |server|
        expect(run_against(server)).to eq(1)
      end

      expect(err).to include("specguard-coverage: HTTP 400 — the endpoint rejected the payload — coverage[f1.rb]")
      expect(err).to include("coverage[f3.rb]").and include("and 2 more")
      expect(err).not_to include("coverage[f4.rb]")
      expect(out).to be_empty
    end
  end

  describe "a 400 repository_required — a setup refusal" do
    # @intent: { entity: "specguard-coverage", action: "report a setup refusal", behavior: "a 400 repository_required exits 2 and names SPECGUARD_REPOSITORY_ID on one line with no reasons list", layer: "unit" }
    it "exits 2, names SPECGUARD_REPOSITORY_ID, and lists no reasons" do
      body = JSON.generate("message" => "this key reaches several repositories; name one",
                           "details" => ["acme/a", "acme/b"], "reason" => "repository_required")

      StubIngestEndpoint.run(status: 400, body: body) do |server|
        expect(run_against(server)).to eq(2)
      end

      expect(err).to include("specguard-coverage: HTTP 400 — this agent key reaches several repositories — " \
                             "set SPECGUARD_REPOSITORY_ID to one of them")
      expect(err).not_to include("rejected the payload")
      expect(err.lines.grep(/HTTP 400/).length).to eq(1)
      expect(err.lines.grep(/^\s+- /)).to be_empty
      expect(out).to be_empty
    end

    # @intent: { entity: "specguard-coverage", action: "report a setup refusal", behavior: "a 400 with another or no reason keeps exit 1", layer: "unit" }
    it "keeps a 400 with no reason, another reason or a non-string reason at exit 1" do
      ['{"message":"x"}', '{"message":"x","reason":"nope"}', '{"message":"x","reason":7}', "<html>"].each do |body|
        StubIngestEndpoint.run(status: 400, body: body) do |server|
          expect(run_against(server)).to eq(1), body
        end
      end
    end
  end

  describe "2 — this tool could not do its job" do
    {
      401 => "the API key was not accepted",
      429 => "rate limited by the endpoint",
      500 => "HTTP 500",
      503 => "HTTP 503"
    }.each do |status, wording|
      # @intent: { entity: "specguard-coverage", action: "report an unanswered delivery", behavior: "a 401, 429 or 5xx exits 2, because none of them is a verdict about the coverage", layer: "unit" }
      it "exits 2 for a #{status}" do
        StubIngestEndpoint.run(status: status, body: "{}") do |server|
          expect(run_against(server)).to eq(2)
        end

        expect(err).to include("HTTP #{status}").and include(wording)
      end
    end

    # @intent: { entity: "specguard-coverage", action: "report a missing run", behavior: "a 404 exits 2 and prints the platform's own ingest-the-run-first message, not the ingest URL advice", layer: "unit" }
    it "exits 2 for a 404 and prints the platform's own ingest-first message" do
      message = "No ingested run matches this coverage report — ingest the run first (POST /api/v1/ingest), then upload its coverage."
      body = JSON.generate("error" => "not_found", "message" => message)

      StubIngestEndpoint.run(status: 404, body: body) do |server|
        expect(run_against(server)).to eq(2)
      end

      expect(err.lines.last).to eq("specguard-coverage: HTTP 404 — #{message}\n")
      expect(err).not_to include("no ingest endpoint at that URL")
    end

    # @intent: { entity: "specguard-coverage", action: "report a bodiless 404", behavior: "a 404 whose body says nothing falls back to a sentence naming both causes", layer: "unit" }
    it "says both things a bodiless 404 could mean" do
      StubIngestEndpoint.run(status: 404, body: "<html>nope</html>") do |server|
        expect(run_against(server)).to eq(2)
      end

      expect(err).to include("HTTP 404").and include("ingest the run first").and include("SPECGUARD_ENDPOINT")
    end

    # @intent: { entity: "specguard-coverage", action: "report an unreachable endpoint", behavior: "a connection that fails exits 2 and names the error", layer: "unit" }
    it "exits 2 when the endpoint cannot be reached" do
      code = described_class.new(stdout: stdout, stderr: stderr, cwd: @root,
                                 env: env.merge("SPECGUARD_ENDPOINT" => dead_endpoint)).run([coverage_file])

      expect(code).to eq(2)
      expect(err).to match(/specguard-coverage: Errno::ECONNREFUSED/)
    end

    # @intent: { entity: "specguard-coverage", action: "refuse an unreadable file", behavior: "a missing file, a directory and an unreadable file each exit 2 without sending anything", layer: "unit" }
    it "exits 2 for a file that is missing or a directory, sending nothing" do
      StubIngestEndpoint.run do |server|
        expect(run_against(server, [File.join(@root, "nope.json")])).to eq(2)
        expect(err).to include("no such file").and include("nope.json")

        expect(run_against(server, [@root])).to eq(2)
        expect(err).to include("is a directory")

        expect(server.requests).to be_empty
      end
    end

    # @intent: { entity: "specguard-coverage", action: "refuse an unreadable file", behavior: "a file the process may not read exits 2 with one named line", layer: "unit" }
    it "exits 2 for a file it may not read" do
      path = coverage_file
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with(path).and_raise(Errno::EACCES, path)

      StubIngestEndpoint.run do |server|
        expect(run_against(server, [path])).to eq(2)
        expect(server.requests).to be_empty
      end
      expect(err).to include("could not read").and include("Permission denied")
    end

    # @intent: { entity: "specguard-coverage", action: "refuse a resultset file", behavior: "a .resultset.json exits 2 with one named line and sends nothing", layer: "unit" }
    it "exits 2 for a .resultset.json, naming it, and sends nothing" do
      StubIngestEndpoint.run do |server|
        expect(run_against(server, [coverage_file("simplecov_resultset.json")])).to eq(2)

        expect(server.requests).to be_empty
      end

      expect(err).to eq("specguard-coverage: error: this looks like SimpleCov's .resultset.json, not the " \
                        "coverage.json the JSON formatter writes — point specguard-coverage at coverage/coverage.json\n")
    end

    # @intent: { entity: "specguard-coverage", action: "refuse non-JSON input", behavior: "a file that is not JSON exits 2 and sends nothing", layer: "unit" }
    it "exits 2 for a file that is not JSON, sending nothing" do
      path = File.join(@root, "garbage.json")
      File.write(path, "<<<not json")

      StubIngestEndpoint.run do |server|
        expect(run_against(server, [path])).to eq(2)
        expect(server.requests).to be_empty
      end
      expect(err).to include("not valid JSON")
    end

    # @intent: { entity: "specguard-coverage", action: "refuse missing configuration", behavior: "no endpoint, no API key and no commit each exit 2 naming the variable to set, before the file is read", layer: "unit" }
    it "exits 2 naming the variable when the endpoint, key or commit is missing" do
      path = coverage_file
      {
        "SPECGUARD_ENDPOINT" => "SPECGUARD_ENDPOINT",
        "SPECGUARD_API_KEY" => "SPECGUARD_API_KEY"
      }.each do |name, mention|
        stderr.truncate(0)
        stderr.rewind
        environment = env.merge("SPECGUARD_ENDPOINT" => "http://127.0.0.1:9").merge(name => nil).compact
        code = described_class.new(stdout: stdout, stderr: stderr, env: environment, cwd: @root).run([path])

        expect(code).to eq(2)
        expect(err).to include(mention)
      end

      no_commit = SpecGuard::Client::Configuration.new(env: {}, git: Struct.new(:commit_sha, :branch).new(nil, nil))
      allow(SpecGuard::Client::Configuration).to receive(:new).and_return(no_commit)
      no_commit.endpoint = "http://127.0.0.1:9"
      no_commit.api_key = "sgk_x"
      stderr.truncate(0)
      stderr.rewind

      expect(described_class.new(stdout: stdout, stderr: stderr, env: {}, cwd: @root).run([path])).to eq(2)
      expect(err).to include("no commit is known").and include("SPECGUARD_COMMIT_SHA")
    end

    # @intent: { entity: "specguard-coverage", action: "validate the repository id", behavior: "a repository id outside the allowed pattern exits 2 before any request is made", layer: "unit" }
    it "exits 2 for a repository id outside the allowed pattern, sending nothing" do
      StubIngestEndpoint.run do |server|
        code = run_against(server, extra: { "SPECGUARD_API_KEY" => "sga_agent", "SPECGUARD_REPOSITORY_ID" => "../42" })

        expect(code).to eq(2)
        expect(server.requests).to be_empty
      end
      expect(err).to include("SPECGUARD_REPOSITORY_ID must be a numeric repository id or owner/name")
    end

    # @intent: { entity: "specguard-coverage", action: "validate the endpoint", behavior: "a scheme-less endpoint exits 2 as a configuration error rather than a delivery failure", layer: "unit" }
    it "exits 2 for an endpoint that is not an http(s) URL" do
      code = described_class.new(stdout: stdout, stderr: stderr, cwd: @root,
                                 env: env.merge("SPECGUARD_ENDPOINT" => "specguard.example.com")).run([coverage_file])

      expect(code).to eq(2)
      expect(err).to include("error: endpoint must be an http:// or https:// URL")
    end

    # @intent: { entity: "specguard-coverage", action: "refuse misuse", behavior: "an unknown flag and more than one file each exit 2", layer: "unit" }
    it "exits 2 for an unknown flag and for two files" do
      expect(cli.run(["--bogus"])).to eq(2)
      expect(err).to include("error:").and include("--bogus")
      expect(cli.run(%w[a.json b.json])).to eq(2)
      expect(err).to include("one file at a time")
    end

    # @intent: { entity: "specguard-coverage", action: "never raise", behavior: "an unexpected internal failure is an exit 2 labelled internal error, never an exception", layer: "unit" }
    it "turns an unexpected internal failure into exit 2" do
      allow(SpecGuard::Client::CoveragePayload).to receive(:new).and_raise(NoMethodError, "boom")

      StubIngestEndpoint.run do |server|
        expect(run_against(server)).to eq(2)
      end
      expect(err).to eq("specguard-coverage: internal error: NoMethodError: boom\n")
    end
  end

  describe "--version and --help" do
    # @intent: { entity: "specguard-coverage", action: "print the version", behavior: "--version prints the gem version, exits 0 and sends nothing", layer: "unit" }
    it "prints the version and exits 0" do
      expect(cli.run(["--version"])).to eq(0)
      expect(out).to eq("specguard-ruby #{SpecGuard::VERSION}\n")
    end

    # @intent: { entity: "specguard-coverage", action: "print usage", behavior: "--help prints the banner and the exit-code contract and exits 0", layer: "unit" }
    it "prints usage and exits 0" do
      expect(cli.run(["--help"])).to eq(0)
      expect(out).to include("Usage: specguard-coverage").and include("Exit codes:")
    end
  end
end
