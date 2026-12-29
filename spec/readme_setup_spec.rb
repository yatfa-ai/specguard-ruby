# frozen_string_literal: true

# Seal for SPGD-2199: the README opens with a short `## Setup` block — two
# variables, one ingest key, one answered example — before Install, mirroring
# specguard-ts's `test/readme-setup.test.ts`. Detail stays below it, in
# Install, The formatter and Shipping the run to SpecGuard.
RSpec.describe "the README Setup section" do
  readme_path = File.expand_path("../README.md", __dir__)
  readme = File.read(readme_path)

  setup_heading = "## Setup"

  # Smallest line count that fits the block today, with slack — not a count to keep in prose.
  max_setup_lines = 40

  first_heading = lambda do |text|
    text.each_line(chomp: true).find { |line| line.start_with?("## ") }
  end

  # Lines after `## Setup` up to the next `## ` heading; raises when the heading is absent.
  setup_body = lambda do |text|
    lines = text.each_line(chomp: true).to_a
    start = lines.index(setup_heading)
    raise "README.md has no #{setup_heading.inspect} heading" if start.nil?

    rest = lines.drop(start + 1)
    stop = rest.index { |line| line.start_with?("## ") }
    stop ? rest.take(stop) : rest
  end

  # Every check the Setup section must pass; raises on the first violation.
  check_setup = lambda do |text|
    unless first_heading.call(text) == setup_heading
      raise "the first \"## \" heading must be #{setup_heading.inspect}, got #{first_heading.call(text).inspect}"
    end

    body = setup_body.call(text)
    joined = body.join("\n")
    %w[SPECGUARD_ENDPOINT SPECGUARD_API_KEY latest_run.slowest_examples sgk_ sga_].each do |needle|
      raise "the Setup section must name #{needle}" unless joined.include?(needle)
    end
    %w[SPECGUARD_USER_API_KEY SPECGUARD_AGENT_API_KEY].each do |variable|
      raise "the Setup section must not mention #{variable}" if joined.include?(variable)
    end
    raise "the Setup section is #{body.length} lines; keep it under #{max_setup_lines}" if body.length > max_setup_lines
  end

  # @intent: { entity: "README Setup section", action: "open the README", behavior: "the first level-two heading is Setup and the section names both variables, both ingest key kinds and the slowest-examples answer path", layer: "unit" }
  it "opens with a short Setup block naming the two variables, one key and the answered example" do
    expect { check_setup.call(readme) }.not_to raise_error
    expect(first_heading.call(readme)).to eq(setup_heading)
  end

  # @intent: { entity: "README Setup section", action: "precede Install", behavior: "the Setup heading comes before the Install heading", layer: "unit" }
  it "comes before Install" do
    lines = readme.each_line(chomp: true).to_a
    setup = lines.index(setup_heading)
    install = lines.index("## Install")

    expect(setup).not_to be_nil
    expect(install).not_to be_nil
    expect(setup).to be < install
  end

  # @intent: { entity: "README Setup section", action: "name environment variables", behavior: "the only SPECGUARD_ variables named are the endpoint, the API key and the repository picker", layer: "unit" }
  it "names no variable beyond the two exports and the repository picker" do
    variables = setup_body.call(readme).join("\n").scan(/SPECGUARD_[A-Z_]+/).uniq.sort

    expect(variables).to eq(%w[SPECGUARD_API_KEY SPECGUARD_ENDPOINT SPECGUARD_REPOSITORY_ID])
  end

  # @intent: { entity: "README Setup section", action: "state the one-repository rule", behavior: "the section says a key reaching several repositories is refused with a 400 and that owner/name picks one", layer: "unit" }
  it "states the several-repository 400 and the owner/name picker" do
    text = setup_body.call(readme).join("\n")

    expect(text).to include("`400`")
    expect(text).to include("owner/name")
    expect(text).to include("sgu_")
  end

  # @intent: { entity: "README Setup section", action: "be checked", behavior: "a README without the Setup heading, moved heading, answer path, or with an agent/user key variable or excess length fails the check", layer: "unit" }
  it "negative controls: each broken README fails the check" do
    # Control: the checker accepts the real README, so the failures below are
    # caused by the edit and not by a locator that never matched.
    expect { check_setup.call(readme) }.not_to raise_error

    renamed = readme.sub(setup_heading, "## Quick start")
    expect(renamed).not_to eq(readme)
    expect { check_setup.call(renamed) }.to raise_error(RuntimeError)

    demoted = readme.sub(/^## Setup\n/, "## Install first\n\n## Setup\n")
    expect(demoted).not_to eq(readme)
    expect { check_setup.call(demoted) }.to raise_error(RuntimeError)

    no_answer = readme.gsub("latest_run.slowest_examples", "latest_run.something_else")
    expect(no_answer).not_to eq(readme)
    expect { check_setup.call(no_answer) }.to raise_error(RuntimeError)

    %w[SPECGUARD_USER_API_KEY SPECGUARD_AGENT_API_KEY].each do |variable|
      leaked = readme.sub(setup_heading, "#{setup_heading}\n\nSet `#{variable}`.")
      expect { check_setup.call(leaked) }.to raise_error(RuntimeError, /#{variable}/)
    end

    too_long = readme.sub(setup_heading, "#{setup_heading}\n#{"filler line\n" * max_setup_lines}")
    expect { check_setup.call(too_long) }.to raise_error(RuntimeError, /lines/)
  end
end
