# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/duplicate_adjudicator/index"

class IndexTest < Minitest::Test
  PATHS = ["Creators/Ann/Dragon", "Creators/Ann/Castle/Tower", "Creators/Bob", "Creators Two/Cat", "animals", ".", "", nil].freeze

  def test_lists_only_top_level_folders_by_default
    assert_equal ["animals", "Creators", "Creators Two"], choices
    assert_equal choices, choices("")
  end

  def test_adds_immediate_subfolders_of_the_current_folder
    assert_equal ["animals", "Creators", "Creators Two", "Creators/Ann", "Creators/Bob"], choices("Creators")
  end

  def test_keeps_parents_of_a_nested_folder
    assert_equal ["animals", "Creators", "Creators Two", "Creators/Ann", "Creators/Ann/Castle", "Creators/Ann/Dragon"],
      choices("Creators/Ann")
  end

  def test_keeps_a_current_folder_with_no_subfolders
    assert_includes choices("Creators/Bob"), "Creators/Bob"
    refute_includes choices("Creators/Bob"), "Creators/Ann"
  end

  private

  def choices(current = nil)
    DuplicateAdjudicator::Index.folder_choices(PATHS, current)
  end
end
