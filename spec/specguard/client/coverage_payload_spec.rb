# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"

require "specguard/client/coverage_payload"

# The translation `specguard-coverage` makes between SimpleCov's `coverage.json`
# and the body `CoverageIngest::Payload` accepts. The platform's validator is the
# oracle for the target shape — its class comment states the accepted form — so
# the examples below assert the accepted form key by key rather than "something
# was built".
RSpec.describe SpecGuard::Client::CoveragePayload do
  let(:sha) { "0d4a1f2c9b8e7d6a5f4c3b2a1908f7e6d5c4b3a2" }

  around do |example|
    Dir.mktmpdir("specguard-coverage") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  def fixture_text(name, root: @root)
    File.read(fixture_path(File.join("coverage", name))).gsub("__ROOT__", root)
  end

  def build(text, ci_run_id: nil, cwd: @root)
    described_class.new(text, commit_sha: sha, ci_run_id: ci_run_id, cwd: cwd)
  end

  describe "the translation" do
    # @intent: { entity: "coverage payload", action: "re-express file keys", behavior: "absolute keys under the path root become repo-relative, and a file outside it is dropped and counted", layer: "unit" }
    it "makes keys repo-relative and counts the file outside the root rather than shipping it absolute" do
      payload = build(fixture_text("simplecov_coverage.json"))

      expect(payload.body["coverage"].keys).to eq(%w[app/models/user.rb lib/util.rb])
      expect(payload.skipped).to eq(1)
    end

    # @intent: { entity: "coverage payload", action: "map ignored lines", behavior: "the string ignored in a lines array is sent as null and every other entry is untouched", layer: "unit" }
    it "turns an ignored line into null and leaves the other entries alone" do
      payload = build(fixture_text("simplecov_coverage.json"))

      expect(payload.body["coverage"]["app/models/user.rb"]["lines"]).to eq([nil, 1, 0, nil, 3, nil])
    end

    # @intent: { entity: "coverage payload", action: "pass branches through", behavior: "branches ride only on the file that had an array, and the key is absent on a file without one", layer: "unit" }
    it "passes branches through on the file that had them and omits the key on the file that did not" do
      coverage = build(fixture_text("simplecov_coverage.json")).body["coverage"]

      expect(coverage["app/models/user.rb"]["branches"].map { |b| b["coverage"] }).to eq([1, 0])
      expect(coverage["lib/util.rb"]).to eq("lines" => [1, 1, nil])
    end

    # @intent: { entity: "coverage payload", action: "omit a null branches value", behavior: "a null branches value is left off rather than forwarded, because the platform refuses a null there", layer: "unit" }
    it "leaves a null branches value off instead of forwarding it" do
      text = JSON.generate("coverage" => { "#{@root}/a.rb" => { "lines" => [1], "branches" => nil } })

      expect(build(text).body["coverage"]["a.rb"]).to eq("lines" => [1])
    end

    # @intent: { entity: "coverage payload", action: "carry the run identity", behavior: "the body carries commit_sha, ci_run_id only when one is known, and the coverage map", layer: "unit" }
    it "carries commit_sha, and ci_run_id only when there is one" do
      text = fixture_text("simplecov_coverage.json")

      expect(build(text).body.keys).to eq(%w[commit_sha coverage])
      expect(build(text, ci_run_id: "17442").body).to include("commit_sha" => sha, "ci_run_id" => "17442")
    end

    # @intent: { entity: "coverage payload", action: "accept an empty report", behavior: "a report naming no files is built as an empty coverage map, since the platform accepts one", layer: "unit" }
    it "builds an empty coverage map for a report with no files" do
      expect(build('{"coverage": {}}').body["coverage"]).to eq({})
    end

    # @intent: { entity: "coverage payload", action: "refuse a report with nothing under the root", behavior: "a report none of whose files lies under the path root is unusable rather than an empty delivery", layer: "unit" }
    it "refuses a report none of whose files lies under the root, rather than sending it empty" do
      text = JSON.generate("coverage" => { "/elsewhere/a.rb" => { "lines" => [1] } })

      expect { build(text) }.to raise_error(described_class::Unusable, /none of the 1 files .* under the path root/)
    end

    # @intent: { entity: "coverage payload", action: "re-express a cwd-relative key", behavior: "a relative key written from a subdirectory run is rebased onto the repository root", layer: "unit" }
    it "rebases a relative key from a subdirectory of the repository onto the repository root" do
      _out, _err, status = Open3.capture3("git", "init", "-q", @root)
      skip "git is not available" unless status.success?
      sub = File.join(@root, "gems", "a")
      FileUtils.mkdir_p(sub)
      text = JSON.generate("coverage" => { "lib/a.rb" => { "lines" => [1] },
                                           "#{sub}/lib/b.rb" => { "lines" => [1] },
                                           "../../../escape.rb" => { "lines" => [1] } })

      payload = build(text, cwd: sub)

      expect(payload.body["coverage"].keys).to eq(%w[gems/a/lib/a.rb gems/a/lib/b.rb])
      expect(payload.skipped).to eq(1)
    end

    # @intent: { entity: "coverage payload", action: "match a symlinked root", behavior: "an absolute key spelled through the real path still matches when the working directory is spelled through a symlink", layer: "unit" }
    it "matches a key spelled through the real path when the working directory is a symlink to it" do
      link = "#{@root}-link"
      File.symlink(@root, link)
      text = JSON.generate("coverage" => { "#{@root}/a.rb" => { "lines" => [1] } })

      expect(build(text, cwd: link).body["coverage"].keys).to eq(["a.rb"])
    ensure
      File.unlink(link) if link && File.symlink?(link)
    end
  end

  describe "input that is not a formatter coverage.json" do
    # @intent: { entity: "coverage payload", action: "refuse a resultset file", behavior: "a .resultset.json wrapped in a command-name object is named for what it is, not delivered", layer: "unit" }
    it "names a command-name-wrapped .resultset.json" do
      expect { build(fixture_text("simplecov_resultset.json")) }
        .to raise_error(described_class::Unusable, /\.resultset\.json, not the coverage\.json/)
    end

    # @intent: { entity: "coverage payload", action: "refuse object-form branches", behavior: "a file whose branches value is an object is refused by name even inside an otherwise formatter-shaped document", layer: "unit" }
    it "refuses a file whose branches value is an object" do
      text = JSON.generate("coverage" => { "#{@root}/a.rb" => { "lines" => [1], "branches" => { "[:if, 0]" => { "x" => 1 } } } })

      expect { build(text) }.to raise_error(described_class::Unusable, %r{a\.rb`?: `branches` is an object})
    end

    # @intent: { entity: "coverage payload", action: "refuse legacy array entries", behavior: "a file entry that is a bare line array is refused as the legacy resultset form", layer: "unit" }
    it "refuses a file entry that is a bare array of lines" do
      text = JSON.generate("coverage" => { "#{@root}/a.rb" => [1, nil, 0] })

      expect { build(text) }.to raise_error(described_class::Unusable, /legacy \.resultset\.json form/)
    end

    # @intent: { entity: "coverage payload", action: "refuse non-JSON", behavior: "text that is not JSON is unusable with one named line", layer: "unit" }
    it "refuses text that is not JSON" do
      expect { build("not json {") }.to raise_error(described_class::Unusable, /not valid JSON/)
    end

    # @intent: { entity: "coverage payload", action: "refuse a non-object document", behavior: "a JSON array at the top level is unusable", layer: "unit" }
    it "refuses a top-level array" do
      expect { build("[1, 2]") }.to raise_error(described_class::Unusable, /Array JSON/)
    end

    # @intent: { entity: "coverage payload", action: "refuse a document with no coverage map", behavior: "an object without a coverage key is unusable", layer: "unit" }
    it "refuses an object with no coverage key" do
      expect { build('{"meta": {}}') }.to raise_error(described_class::Unusable, /no `coverage` object/)
    end
  end
end
