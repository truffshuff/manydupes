# frozen_string_literal: true

require "fileutils"
require "minitest/autorun"
require "open3"
require "tmpdir"

class PackageTest < Minitest::Test
  CHECK = File.expand_path("../bin/check-package", __dir__)
  GEMSPEC = "duplicate_adjudicator/duplicate_adjudicator.gemspec"
  VERSION_FILE = "duplicate_adjudicator/lib/duplicate_adjudicator/version.rb"

  def test_accepts_a_package_with_folder_entries
    output, status = check([GEMSPEC, VERSION_FILE])
    assert status.success?, output
  end

  def test_rejects_a_package_without_folder_entries
    output, status = check([GEMSPEC, VERSION_FILE], "-D")
    refute status.success?
    assert_includes output, "no folder entries"
  end

  def test_rejects_a_package_with_the_plugin_nested_too_deep
    output, status = check(["duplicate_adjudicator/#{GEMSPEC}", "duplicate_adjudicator/README.md", "duplicate_adjudicator/docs/a.md"])
    refute status.success?
    assert_includes output, "would not find"
  end

  def test_rejects_a_package_with_another_filename
    output, status = check([GEMSPEC, VERSION_FILE], name: "manydupes.zip")
    refute status.success?
    assert_includes output, "name the file"
  end

  private

  def check(files, *options, name: "duplicate_adjudicator.zip")
    Dir.mktmpdir do |directory|
      files.each do |file|
        path = File.join(directory, file)
        FileUtils.mkdir_p(File.dirname(path))
        FileUtils.touch(path)
      end
      output, status = Open3.capture2e("zip", "-qr", *options, name, "duplicate_adjudicator", chdir: directory)
      assert status.success?, output
      Open3.capture2e(RbConfig.ruby, CHECK, File.join(directory, name))
    end
  end
end
