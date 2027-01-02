# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/duplicate_adjudicator/index"
require_relative "../lib/duplicate_adjudicator/review_store"

class ReviewStoreTest < Minitest::Test
  def test_updates_survive_a_new_session_and_are_account_scoped
    Dir.mktmpdir do |directory|
      data = File.join(directory, "reviews")
      digest = "f" * 128
      first = DuplicateAdjudicator::ReviewStore.new(data, 50)
      first.update(digest, "snapshot") { |state| state["decision"] = {"type" => "keep"} }
      second = DuplicateAdjudicator::ReviewStore.new(data, 50)
      fourth = DuplicateAdjudicator::ReviewStore.new(data, 51)
      assert_equal({"type" => "keep"}, second.read(digest)["decision"])
      assert_nil fourth.read(digest)
      second.update(digest, "snapshot") { |state| state["copies"] |= ["one-copy"] }
      second.update(digest, "snapshot", import: true) { flunk "An import overwrote a newer decision" }
      assert_equal ["one-copy"], first.read(digest)["copies"]
      assert_equal({"type" => "keep"}, first.read(digest)["decision"])
      second.update(digest, "changed-snapshot") { |state| state["decision"] = nil }
      assert_empty first.read(digest)["copies"]
      assert_nil first.read(digest)["decision"]
    end
  end

  def test_carries_over_a_review_with_an_equivalent_fingerprint
    with_store do |store|
      store.update(DIGEST, "old") { |state| state["copies"] |= ["one"] }
      store.update(DIGEST, "new", previous: "old") { |state| state["copies"] |= ["two"] }
      assert_equal({"fingerprint" => "new", "copies" => %w[one two]}, store.read(DIGEST))
      store.update(DIGEST, "changed", previous: "unrelated") {}
      assert_empty store.read(DIGEST)["copies"]
    end
  end

  def test_lists_groups_saved_for_later_and_rebuilds_a_damaged_list
    with_store do |store, directory|
      assert_empty store.later
      other = "a" * 128
      [DIGEST, other].each { |digest| store.update(digest, "f") { |state| state["decision"] = {"type" => "later"} } }
      assert_equal [DIGEST, other].sort, store.later.sort
      store.update(other, "f") { |state| state["decision"] = {"type" => "keep"} }
      assert_equal [DIGEST], store.later
      File.write(File.join(directory, "1", ".later.json"), "{")
      assert_equal [DIGEST], store.later
      assert_equal [DIGEST, other].sort, store.reviewed_digests.sort
    end
  end

  def test_remembers_linked_groups_until_any_account_separates_them
    with_store do |store, directory|
      fingerprint = "a" * 64
      reopened = -> { DuplicateAdjudicator::ReviewStore.new(directory, 1) }
      store.add_linked({DIGEST => fingerprint}, since: Time.now.to_i)
      assert reopened.call.linked?(DIGEST, fingerprint)
      assert reopened.call.known_linked?(DIGEST)
      refute reopened.call.linked?(DIGEST, "b" * 64)

      DuplicateAdjudicator::ReviewStore.forget_linked(DIGEST, root: directory)
      refute reopened.call.known_linked?(DIGEST)
      # A scan that began before the copies were separated must not bring the entry back.
      reopened.call.add_linked({DIGEST => fingerprint}, since: Time.now.to_i - 5)
      refute reopened.call.known_linked?(DIGEST)
      reopened.call.add_linked({DIGEST => fingerprint}, since: Time.now.to_i + 1)
      assert reopened.call.known_linked?(DIGEST)

      old = Time.now.to_i - 8 * 86_400
      File.write(File.join(directory, "1", ".linked.json"), JSON.generate(DIGEST[0, 32] => [fingerprint[0, 16], old]))
      refute reopened.call.known_linked?(DIGEST)
      File.write(File.join(directory, "1", ".linked.json"), "{")
      refute reopened.call.known_linked?(DIGEST)
    end
  end

  private

  DIGEST = "f" * 128

  def with_store
    Dir.mktmpdir { |directory| yield DuplicateAdjudicator::ReviewStore.new(directory, 1), directory }
  end
end
