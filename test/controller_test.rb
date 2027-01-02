# frozen_string_literal: true

require "minitest/autorun"
ENV["TEST_QUEUE"] = "test"
require_relative "support/manyfold_app"
require "rails/test_help"

class ControllerTest < ActionDispatch::IntegrationTest
  include LibraryFixtures
  include ActiveJob::TestHelper

  Reviews = DuplicateAdjudicator::ReviewsController
  ROOT = "/duplicate_adjudicator"

  def setup
    super
    ActionController::Base.allow_forgery_protection = false
  end

  def test_requires_an_administrator
    ApplicationController.user = User.new(2, admin: false)
    get ROOT
    assert_response :unauthorized
    post "#{ROOT}/backups/#{SecureRandom.uuid}/purge", params: {confirm: "1"}, as: :json
    assert_response :unauthorized
  end

  def test_queue_lists_the_largest_savings_first_and_shows_them
    small = duplicate("a/x.stl", "b/x.stl", content: "s" * 10)
    large = duplicate("a/y.stl", "b/y.stl", content: "l" * 5000)
    get ROOT
    assert_equal [large, small].map { |files| files.first.digest }, queued
    assert_select ".da-group-count", text: /Up to 4.88 KB saved/
    get ROOT, params: {sort: "checksum"}
    assert_equal [large, small].map { |files| files.first.digest }.sort, queued
  end

  def test_needs_review_skips_finished_groups_on_the_server
    acknowledged = duplicate("a/1.stl", "b/1.stl", content: "1" * 90)
    acknowledge(acknowledged)
    kept = duplicate("a/2.txt", "b/2.txt", content: "2" * 80, warnings: false)
    decide(kept, "keep")
    open = duplicate("a/3.stl", "b/3.stl", content: "3" * 70)
    decide(open, "reviewed")
    later = duplicate("a/4.stl", "b/4.stl", content: "4" * 60)
    acknowledge(later)
    decide(later, "later")
    partly = duplicate("a/5.stl", "b/5.stl", "c/5.stl", content: "5" * 50)
    acknowledge(partly.first(2))
    get ROOT
    assert_equal [open, later, partly].map { |files| files.first.digest }.sort, queued.sort
    get ROOT, params: {review: "all"}
    assert_equal 5, queued.size
  end

  def test_pages_continue_past_finished_groups_without_gaps_or_repeats
    groups = (1..60).map { |i| duplicate("a/#{i}.stl", "b/#{i}.stl", content: "x" * i) }
    groups.each_with_index { |files, i| acknowledge(files) if i.even? }
    expected = groups.each_slice(2).map { |_, files| files.first.digest }
    %w[savings checksum].each do |sort|
      seen = []
      get ROOT, params: {sort: sort}
      loop do
        seen.concat(queued)
        link = css_select("[data-queue-next]").first
        break unless link

        get link["href"]
      end
      assert_equal expected.sort, seen.sort
      assert_equal seen.uniq, seen
    end
  end

  def test_groups_per_page_is_remembered
    60.times { |i| duplicate("a/#{i}.txt", "b/#{i}.txt", content: "x" * (i + 1), warnings: false) }
    get ROOT
    assert_equal 24, queued.size
    get ROOT, params: {per_page: "50"}
    assert_equal 50, queued.size
    assert_match(%r{path=#{ROOT};.*httponly; samesite=lax}io, Array(response.headers["Set-Cookie"]).join("\n"))
    shown = queued
    get css_select("[data-queue-next]").first["href"]
    assert_equal 10, (queued - shown).size
    assert_select "#per_page option[selected]", "50"
    get "#{ROOT}/summary"
    assert_equal "2 pages", response.parsed_body["pages"]
    get ROOT, params: {review: "all"}
    assert_equal 50, queued.size
    ["7", "100000", "-1", ["1000"]].each do |value|
      get ROOT, params: {per_page: value}
      assert_equal 50, queued.size
    end
    get ROOT, params: {per_page: "1000"}
    assert_equal 60, queued.size
    with_constant(Reviews, :REFILL_GROUPS, 5) { get ROOT, params: {refill: "1"} }
    assert_equal 5, queued.size
    assert_predicate css_select("[data-queue-refill]").first["data-next-after"], :present?
  end

  def test_one_request_never_covers_a_whole_large_page
    digests = (1..25).map { |i| Digest::SHA512.hexdigest(i.to_s) }
    get ROOT, params: {per_page: "1000"}
    post "#{ROOT}/page-links/plan", params: {digests: digests, keeper_rule: "shortest"}
    assert_response :bad_request
    post "#{ROOT}/queue-links", params: {digests: digests}
    assert_response :bad_request
    post "#{ROOT}/page-links/keep", params: {groups: digests.to_h { |digest| [digest, "0" * 64] }}
    assert_response :bad_request
  end

  def test_a_slow_scan_returns_a_cursor_that_finishes_the_queue
    pending = (1..60).map { |i| duplicate("a/#{i}.stl", "b/#{i}.stl", content: "x" * i, warnings: false) }
    pending.drop(1).each { |files| decide(files, "reviewed") }
    with_setting(:first_scan_seconds, 0) do
      get ROOT
      assert_empty queued
      cursor = css_select("[data-review-queue]").first["data-next-after"]
      assert_predicate cursor, :present?
      get ROOT, params: {refill: "1", after: cursor}
      assert_equal [pending.first.first.digest], queued
      assert_equal "", css_select("[data-queue-refill]").first["data-next-after"].to_s
    end
  end

  def test_skipping_many_finished_groups_repeats_the_grouping_query_rarely
    groups = (1..40).map { |i| duplicate("a/#{i}.stl", "b/#{i}.stl", content: "x" * i, warnings: false) }
    groups.drop(1).each { |files| decide(files, "reviewed") }
    queries = 0
    count = ->(*, payload) { queries += 1 if payload[:sql].include?("GROUP BY") }
    with_constant(Reviews, :SCAN_ROWS, 4) do
      ActiveSupport::Notifications.subscribed(count, "sql.active_record") { get ROOT }
    end
    assert_equal [groups.first.first.digest], queued
    assert_equal 2, queries
  end

  def test_linking_several_copies_writes_the_record_list_once
    files = duplicate(*("a".."e").map { |name| "#{name}/1.stl" })
    form = plan_links(files)
    writes = 0
    spy = Module.new { define_method(:write_index) { |entries| (writes += 1) && super(entries) } }
    DuplicateAdjudicator::StorageOperations.prepend(spy)
    submit(form)
    assert_equal 1, writes
    index = JSON.parse(SANDBOX.join("duplicates", ".manydupes-index.json").read)
    assert_equal ["linked"] * 4, index["batches"].values.map { |batch| batch["state"] }
  end

  def test_refill_drops_groups_that_already_share_storage
    files = duplicate("a/1.stl", "b/1.stl", warnings: false)
    File.unlink(files.last.full_path)
    File.link(files.first.full_path, files.last.full_path)
    get ROOT
    assert_equal 1, queued.size
    get ROOT, params: {refill: "1"}
    assert_empty queued
  end

  def test_linked_groups_are_looked_up_once_and_return_when_restored
    files = duplicate("a/1.stl", "b/1.stl", warnings: false)
    ApplicationController.user = User.new(2)
    id = link_all(files).first
    ApplicationController.user = User.new(1)
    lookups = count_link_lookups do
      get ROOT, params: {refill: "1"}
      assert_empty queued
    end
    assert_equal 1, lookups
    lookups = count_link_lookups do
      [{}, {refill: "1"}].each do |params|
        get ROOT, params: params
        assert_empty queued
      end
    end
    assert_equal 0, lookups
    get "#{ROOT}/summary"
    assert_match(/\b0 groups/, response.parsed_body["groups"])

    # The account that linked the copy restores it.
    ApplicationController.user = User.new(2)
    post "#{ROOT}/backups/#{id}/restore", params: {confirm: "1"}
    ApplicationController.user = User.new(1)
    get ROOT, params: {refill: "1"}
    assert_equal [files.first.digest], queued
  end

  def test_a_linked_group_saved_for_later_stays_in_the_queue_and_the_total
    files = duplicate("a/1.stl", "b/1.stl", warnings: false)
    File.unlink(files.last.full_path)
    File.link(files.first.full_path, files.last.full_path)
    get ROOT, params: {refill: "1"}
    assert_empty queued
    get ROOT, params: {review: "all"}
    assert_equal [files.first.digest], queued

    decide(files, "later")
    get ROOT, params: {refill: "1"}
    assert_equal [files.first.digest], queued
    get "#{ROOT}/summary"
    assert_match(/\b1 group\b/, response.parsed_body["groups"])
  end

  def test_a_slow_scan_stops_between_small_sets_of_linked_groups
    30.times do |i|
      keeper, copy = duplicate("a/#{i}.stl", "b/#{i}.stl", content: "x" * (i + 1), warnings: false)
      File.unlink(copy.full_path)
      File.link(keeper.full_path, copy.full_path)
    end
    with_constant(Reviews, :SCAN_ROWS, 2) do
      with_constant(Reviews, :SCAN_SLICE, 2) do
        with_setting(:refill_scan_seconds, 0.3) do
          lookups = count_link_lookups(delay: 0.1) { get ROOT, params: {refill: "1"} }
          assert_operator lookups, :<=, 10
          assert_empty queued
          assert_predicate css_select("[data-queue-refill]").first["data-next-after"], :present?
        end
      end
    end
  end

  def test_filters_by_file_type_folder_and_text
    model = duplicate("Sets/a/m.stl", "Other/m.stl")
    image = duplicate("Sets/a/p.png", "Other/p.png")
    video = duplicate("Sets/a/v.mp4", "Other/v.mp4")
    {"models" => model, "images" => image, "other" => video}.each do |type, files|
      get ROOT, params: {type: type}
      assert_equal [files.first.digest], queued, type
    end
    get ROOT, params: {type: "bogus"}
    assert_equal 3, queued.size
    get ROOT, params: {folder: "Sets", q: "P.PNG"}
    assert_equal [image.first.digest], queued
    get "#{ROOT}/folders", params: {library: @library.public_id}
    assert_equal %w[Other Sets], response.parsed_body
  end

  def test_summary_counts_unfinished_groups
    duplicate("a/1.stl", "b/1.stl", content: "x" * 2048)
    acknowledge(duplicate("a/2.stl", "b/2.stl"))
    decide(duplicate("a/3.txt", "b/3.txt", warnings: false), "keep")
    get "#{ROOT}/summary"
    assert_equal "About 1 group to review", response.parsed_body["groups"]
    assert_equal "Up to 2 KB of duplicate files", response.parsed_body["savings"]
    assert_equal "1 page", response.parsed_body["pages"]
    get "#{ROOT}/summary", params: {part: "purge"}
    assert_nil response.parsed_body["purge"]
    link_all(duplicate("a/4.stl", "b/4.stl"))
    duplicate("a/5.stl", "b/5.stl")
    with_constant(DuplicateAdjudicator::Index, :GROUPS_PER_PAGE, 1) { get "#{ROOT}/summary" }
    assert_equal "2 pages", response.parsed_body["pages"]
    get "#{ROOT}/summary", params: {part: "purge"}
    assert_match(/\AReview and purge \d/, response.parsed_body["purge"])
  end

  def test_summary_omits_pages_when_nothing_is_left
    get "#{ROOT}/summary"
    assert_nil response.parsed_body["pages"]
  end

  def test_keep_all_copies_acknowledges_warnings_and_copies_without_one
    files = duplicate("a/1.stl", "b/1.stl") + duplicate("c/1.stl", content: "a/1.stl", warnings: false)
    decide(files, "keep")
    assert_response :success
    assert_equal 2, Problem.including_ignored.where(ignored: true).count
    assert_select ".da-review-actions [data-action-result]", text: "Kept all copies and acknowledged 2 Manyfold warnings."
    assert_select "[data-copy-acknowledgment-count]"
    get ROOT
    assert_empty queued
  end

  def test_keep_all_copies_leaves_a_check_in_progress
    files = duplicate("a/1.stl", "b/1.stl")
    Problem.where(problematic_id: files.last.id).update_all(in_progress: true)
    decide(files, "keep")
    assert_equal 1, Problem.including_ignored.where(ignored: true).count
    get ROOT
    assert_equal 1, queued.size
  end

  def test_reviews_survive_a_rename_and_an_upgrade
    files = duplicate("a/1.txt", "b/1.txt", warnings: false)
    snapshot = DuplicateAdjudicator::Index.new(ModelFile.joins(:model)).snapshot(files.first.digest)
    refute_equal snapshot.fingerprint, snapshot.legacy_fingerprint
    store = DuplicateAdjudicator::ReviewStore.new(ENV.fetch("DUPLICATE_ADJUDICATOR_REVIEW_ROOT"), 1)
    store.update(files.first.digest, snapshot.legacy_fingerprint) { |state| state["decision"] = {"type" => "reviewed", "copy" => nil} }
    get ROOT
    assert_empty queued

    decide(files, "reviewed")
    assert_equal snapshot.fingerprint, store.read(files.first.digest)["fingerprint"]
    files.first.model.update!(name: "Renamed", preview_file_id: files.first.id)
    files.last.update!(presupported: true)
    get ROOT
    assert_empty queued

    files.last.model.update!(path: "moved")
    get ROOT
    assert_equal 1, queued.size
  end

  def test_the_comparison_shows_one_preview_and_every_copy
    files = duplicate("a/1.png", "b/1.png", "c/1.png")
    get "#{ROOT}/group/#{files.first.digest}"
    assert_response :success
    assert_select ".da-preview", 1
    assert_select "[data-copy-id]", 3
    decide(files, "prefer", preferred: files.last.public_id)
    get "#{ROOT}/group/#{files.first.digest}"
    assert_equal files.last.public_id, css_select("[data-copy-id]").first["data-copy-id"]
    assert_select "[data-keeper=true] .da-copy-side", "Keeper"
  end

  def test_next_group_skips_finished_groups
    first = duplicate("a/1.stl", "b/1.stl", content: "x" * 30)
    acknowledge(duplicate("a/2.stl", "b/2.stl", content: "x" * 20))
    last = duplicate("a/3.stl", "b/3.stl", content: "x" * 10)
    get "#{ROOT}/group/#{first.first.digest}"
    assert_select "nav a.da-primary[href*='#{last.first.digest}']", "Next group"
  end

  def test_links_a_group_over_several_requests
    files = duplicate("a/1.stl", "b/1.stl", "c/1.stl", "d/1.stl")
    form = plan_links(files)
    with_setting(:link_seconds, 0) do
      submit(form)
      assert_select "[data-link-continuation]", 1
      assert_match "Linked 1 of 3 copies so far.", response.body
      assert_equal 2, files.map { |file| inode(file) }.tally.values.max
      File.write(files[2].full_path, "changed")
      submit(css_select("[data-link-continuation]").first)
      assert_match "Linked 2 of 3 copies so far.", response.body
    end
    submit(css_select("[data-link-continuation]").first)
    assert_select "[data-link-continuation]", 0
    assert_match "2 linked · 1 could not link", response.body
    assert_select ".da-batch-results a[href*='record=']", 2
    assert_equal 2, files.map { |file| inode(file) }.uniq.size
    assert_equal 3, Problem.including_ignored.where(ignored: true).count
  end

  def test_rejects_a_link_plan_after_the_group_changes
    files = duplicate("a/1.stl", "b/1.stl")
    form = plan_links(files)
    duplicate("c/1.stl", content: "a/1.stl")
    submit(form)
    assert_match "comparison changed", response.body
    refute_equal inode(files.first), inode(files.last)
  end

  def test_a_page_plan_totals_savings_and_links_in_the_background
    files = duplicate("a/1.stl", "bb/1.stl", "cc/1.stl")
    groups = page_plan([files])
    assert_match(/Frees up to .* once you purge the saved originals/, response.body)
    run = start_links(groups)
    assert_equal "waiting", link_status(run)["state"]
    refute_equal inode(files.first), inode(files.last)
    get ROOT
    assert_select "[data-link-run='#{run}']"

    perform_enqueued_jobs
    status = link_status(run)
    assert_equal ["finished", 1, 2, 2], status.values_at("state", "done", "copies", "copies_done")
    outcome = status["results"].first
    assert outcome["linked"]
    assert_equal %w[linked linked], outcome["results"].map { |entry| entry["status"] }
    assert_match(/record=/, outcome["results"].first["backup_url"])
    assert_equal 1, files.map { |file| inode(file) }.uniq.size
    assert_equal 0, Problem.count
    get ROOT
    assert_select "[data-link-run='']"
  end

  def test_linking_continues_after_the_account_signs_out
    files = duplicate("a/1.stl", "bb/1.stl")
    start_links(page_plan([files]))
    ApplicationController.user = nil
    get "#{ROOT}/page-links/status"
    assert_response :unauthorized
    perform_enqueued_jobs
    assert_equal 1, files.map { |file| inode(file) }.uniq.size
  end

  def test_an_interrupted_run_continues_without_repeating_groups
    groups = (1..3).map { |i| duplicate("a/#{i}.stl", "bb/#{i}.stl", content: "x" * i) }
    run = start_links(page_plan(groups))
    record = link_run(run)
    first = record.plan["groups"].first["digest"]
    record.add(first, 1, {"results" => [], "error" => "from before"})
    record.path.join("results.jsonl").open("a") { |file| file.write('{"digest":"half') }
    record.write("beat", 1)
    assert_equal "running", link_status(run)["state"]
    post "#{ROOT}/page-links/start", params: {groups: [], confirm: "1"}, as: :json
    assert_response :bad_request
    old = Time.now - 300
    File.utime(old, old, record.path.join("beat"))
    assert_equal "interrupted", link_status(run)["state"]
    clear_enqueued_jobs
    post "#{ROOT}/page-links/resume", params: {run: run}, as: :json
    perform_enqueued_jobs
    status = link_status(run)
    assert_equal ["finished", 3], status.values_at("state", "done")
    assert_equal "from before", status["results"].first["error"]
    assert_equal 2, groups.count { |files| files.map { |file| inode(file) }.uniq.one? }
  end

  def test_background_linking_reports_changed_files_and_finishes_the_rest
    damaged = duplicate("a/1.stl", "bb/1.stl", content: "x" * 50)
    fine = duplicate("a/2.stl", "bb/2.stl", content: "x" * 40)
    moved = duplicate("a/3.stl", "bb/3.stl", content: "x" * 30)
    groups = page_plan([damaged, fine, moved])
    stat = File.stat(damaged.last.full_path)
    File.write(damaged.last.full_path, "y" * 50)
    File.utime(stat.atime, stat.mtime, damaged.last.full_path)
    duplicate("cc/3.stl", content: "x" * 30)
    run = start_links(groups)
    perform_enqueued_jobs
    results = link_status(run)["results"].to_h { |outcome| [outcome["digest"], outcome] }
    assert_equal ["failed"], results[damaged.first.digest]["results"].map { |entry| entry["status"] }
    assert_equal "y" * 50, File.read(damaged.last.full_path)
    assert_equal ["linked"], results[fine.first.digest]["results"].map { |entry| entry["status"] }
    assert_match "indexed copies changed", results[moved.first.digest]["error"]
  end

  def test_background_linking_can_be_stopped_and_runs_one_at_a_time
    files = duplicate("a/1.stl", "bb/1.stl")
    groups = page_plan([files])
    run = start_links(groups)
    post "#{ROOT}/page-links/start", params: {groups: groups, confirm: "1"}, as: :json
    assert_response :conflict
    post "#{ROOT}/page-links/stop", params: {run: run}, as: :json
    assert_response :no_content
    perform_enqueued_jobs
    assert_equal ["stopped", 0], link_status(run).values_at("state", "done")
    refute_equal inode(files.first), inode(files.last)
    refute_equal run, start_links(groups)
  end

  def test_background_linking_needs_a_signed_plan_and_an_administrator
    files = duplicate("a/1.stl", "bb/1.stl")
    groups = page_plan([files])
    [{plan: "forged", targets: ["x"]}, groups.first.merge(targets: ["x"]), groups.first.merge(targets: []), "text"].each do |group|
      post "#{ROOT}/page-links/start", params: {groups: [group], confirm: "1"}, as: :json
      assert_response :conflict
    end
    run = start_links(groups)
    ApplicationController.user = User.new(2)
    get "#{ROOT}/page-links/status", params: {run: run}
    assert_response :not_found
    ApplicationController.user = User.new(1, admin: false)
    perform_enqueued_jobs
    refute_equal inode(files.first), inode(files.last)
  end

  def test_backups_are_grouped_paged_and_found_by_record
    ids = link_all(duplicate(*("a".."e").map { |name| "#{name}/1.stl" }))
    with_constant(Reviews, :BACKUPS_PER_PAGE, 2) do
      get "#{ROOT}/backups"
      assert_select ".da-backup", 2
      assert_select "[aria-current=page]", "Waiting to be purged (4)"
      assert_equal ids.sort, JSON.parse(css_select("[data-purge-form]").first["data-purge-choices"]).map(&:first).sort
      ids.each do |id|
        get "#{ROOT}/backups", params: {record: id}
        assert_select "#backup-#{id}", 1
      end
      get "#{ROOT}/backups", params: {page: "99"}
      assert_select ".da-backup", 2
    end
    get "#{ROOT}/backups", params: {age: "7"}
    assert_select ".da-backup", 0
    get "#{ROOT}/backups", params: {view: "finished"}
    assert_select ".da-backup", 0
  end

  def test_backups_check_only_the_records_on_the_page
    ids = link_all(duplicate(*("a".."e").map { |name| "#{name}/1.stl" }))
    checked = []
    spy = Module.new { define_method(:state) { |batch| checked << batch["id"] and super(batch) } }
    DuplicateAdjudicator::StorageOperations.prepend(spy)
    with_constant(Reviews, :BACKUPS_PER_PAGE, 2) { get "#{ROOT}/backups" }
    assert_equal 2, checked.uniq.size
    assert_equal ids.sort, JSON.parse(css_select("[data-purge-form]").first["data-purge-choices"]).map(&:first).sort
    checked.clear
    get "#{ROOT}/summary", params: {part: "purge"}
    assert_empty checked

    # A record changed outside ManyDupes stays in its tab and says what needs review.
    batch = DuplicateAdjudicator::StorageOperations.new([@library]).read(ids.first)
    target = SANDBOX.join(batch.fetch("target"))
    target.delete
    target.write("replaced")
    get "#{ROOT}/backups", params: {record: ids.first}
    assert_select "#backup-#{ids.first}", text: /keep or delete it yourself/
    assert_select "#backup-#{ids.first} [data-purge-choice]", 0
  end

  def test_clears_records_that_stopped_before_saving_an_original
    ids = link_all(duplicate("a/1.stl", "b/1.stl", "c/1.stl"))
    leftover(ids.first)
    get "#{ROOT}/backups", params: {view: "attention"}
    assert_select "[aria-current=page]", "Needs attention (1)"
    assert_select "#backup-#{ids.first} [data-purge-choice]", 1
    assert_select "[data-purge-form][data-mode=clear]"
    post "#{ROOT}/backups/#{ids.last}/clear", params: {confirm: "1"}, headers: {Accept: "application/json"}
    assert_response :unprocessable_content
    post "#{ROOT}/backups/#{ids.first}/clear", params: {confirm: "1", view: "attention"}
    assert_redirected_to "#{ROOT}/backups?view=attention"
    refute SANDBOX.join("duplicates", ids.first).exist?
    assert SANDBOX.join("duplicates", ids.last).exist?
  end

  def test_finished_links_move_to_waiting_after_the_share_is_mounted_again
    ids = link_all(duplicate("a/1.stl", "b/1.stl", "c/1.stl"))
    ids.each do |id|
      # A remounted share keeps its inode numbers but gets a new device number.
      manifest = SANDBOX.join("duplicates", id, "manifest.json")
      batch = JSON.parse(manifest.read)
      moved = %w[keeper_inode original_inode].to_h { |key| [key, [batch[key][0] + 208, batch[key][1]]] }
      manifest.write(JSON.generate(batch.merge(moved, "state" => "pending")))
    end
    SANDBOX.join("duplicates", ".manydupes-index.json").delete
    get "#{ROOT}/backups", params: {view: "attention"}
    assert_select "[aria-current=page]", "Needs attention (0)"
    get "#{ROOT}/backups"
    assert_select "[aria-current=page]", "Waiting to be purged (2)"
    assert_select "[data-purge-choice]", 2
    post "#{ROOT}/backups/#{ids.first}/purge", params: {confirm: "1"}, headers: {Accept: "application/json"}
    assert_response :success
  end

  def test_needs_attention_reports_what_is_on_disk
    ids = link_all(duplicate("a/1.stl", "b/1.stl", "c/1.stl"))
    ids.each do |id|
      # Write the copy before replacing the saved original, so it cannot reuse the freed inode.
      saved = SANDBOX.join("duplicates", id, "files").glob("**/*.stl").first
      copy = saved.sub_ext(".copy")
      copy.write("a/1.stl")
      File.rename(copy, saved)
      manifest = SANDBOX.join("duplicates", id, "manifest.json")
      manifest.write(JSON.generate(JSON.parse(manifest.read).merge("state" => "pending")))
    end
    SANDBOX.join("duplicates", ".manydupes-index.json").delete
    get "#{ROOT}/backups", params: {view: "attention"}
    assert_select "[data-attention-report] li", 1
    assert_select "[data-attention-report] li", text: /2.*linked to the keeper.*different file than recorded.*same size/m
    assert_select "[data-record-facts]", 2
    with_setting(:attention_report_seconds, -1) { get "#{ROOT}/backups", params: {view: "attention"} }
    assert_select "[data-attention-report]", 0
  end

  def test_purges_as_json_and_reports_a_changed_file
    files = duplicate("a/1.stl", "b/1.stl", "c/1.stl")
    ids = link_all(files)
    post "#{ROOT}/backups/#{ids.first}/purge", params: {confirm: "1"}, headers: {Accept: "application/json"}
    assert_response :success
    assert_operator response.parsed_body["bytes"], :>, 0
    File.write(files.first.full_path, "changed")
    post "#{ROOT}/backups/#{ids.last}/purge", params: {confirm: "1"}, headers: {Accept: "application/json"}
    assert_response :unprocessable_content
    assert_predicate response.parsed_body["error"], :present?
    post "#{ROOT}/backups/#{ids.last}/purge", headers: {Accept: "application/json"}
    assert_response :bad_request
    assert_equal 1, SANDBOX.glob("duplicates/*/files/**/*.stl").size
  end

  def test_purging_in_the_background_goes_on_after_signing_out_and_keeps_changed_files
    files = duplicate("a/1.stl", "b/1.stl", "c/1.stl", "d/1.stl")
    ids = link_all(files)
    restored, damaged, *purged = ids
    SANDBOX.join("duplicates", damaged, "files").glob("**/*.stl").first.write("damaged")
    run = start_purge(ids)
    assert_equal ["waiting", 3], purge_status(run).values_at("state", "records")
    get "#{ROOT}/backups"
    assert_select "[data-purge-run='#{run}']"

    # Restoring an original after it was chosen keeps it.
    post "#{ROOT}/backups/#{restored}/restore", params: {confirm: "1"}
    ApplicationController.user = nil
    get "#{ROOT}/purges/status", params: {run: run}
    assert_response :unauthorized
    perform_enqueued_jobs
    ApplicationController.user = User.new(1)
    status = purge_status(run)
    assert_equal ["finished", 3, 3], status.values_at("state", "done", "copies_done")
    errors, done = status["results"].partition { |result| result["error"] }
    assert_equal [restored, damaged].sort, errors.map { |result| result["id"] }.sort
    assert_match(/1\.stl\z/, errors.first["name"])
    assert_equal purged, done.map { |result| result["id"] }
    assert_equal 1, SANDBOX.glob("duplicates/*/files/**/*.stl").size
    get "#{ROOT}/backups"
    assert_select "[data-purge-run='']"
    assert_select "[aria-current=page]", "Waiting to be purged (1)"
  end

  def test_an_interrupted_purge_continues_and_updates_the_list
    files = duplicate("a/1.stl", "b/1.stl", "c/1.stl", "d/1.stl")
    ids = link_all(files)
    run = start_purge(ids)
    clear_enqueued_jobs
    record = DuplicateAdjudicator::PurgeRun.find(DuplicateAdjudicator::ReviewStore.default(1).folder, run)
    record.record({"id" => ids[0], "name" => "first", "error" => "from before"})
    # The worker was killed after it deleted this original, and before it saved that.
    SANDBOX.join("duplicates", ids[1], "files").glob("**/*.stl").first.delete
    record.write("beat", 1)
    old = Time.now - 300
    File.utime(old, old, record.path.join("beat"))
    assert_equal "interrupted", purge_status(run)["state"]
    post "#{ROOT}/purges/resume", params: {run: run}, as: :json
    perform_enqueued_jobs
    status = purge_status(run)
    assert_equal ["finished", 3], status.values_at("state", "done")
    assert_equal [ids[0]], status["results"].select { |result| result["error"] }.map { |result| result["id"] }
    index = JSON.parse(SANDBOX.join("duplicates", ".manydupes-index.json").read)["batches"]
    assert_equal %w[linked purged purged], ids.map { |id| index[id]["state"] }
    assert_equal "purged", JSON.parse(SANDBOX.join("duplicates", ids[1], "manifest.json").read)["state"]
  end

  def test_background_purging_writes_the_record_list_once_and_can_be_stopped
    files = duplicate(*("a".."e").map { |name| "#{name}/1.stl" })
    ids = link_all(files)
    run = start_purge(ids)
    post "#{ROOT}/purges/start", params: {ids: ids, mode: "purge", confirm: "1"}, as: :json
    assert_response :conflict
    post "#{ROOT}/purges/stop", params: {run: run}, as: :json
    assert_response :no_content
    perform_enqueued_jobs
    assert_equal ["stopped", 0], purge_status(run).values_at("state", "done")
    assert_equal 4, SANDBOX.glob("duplicates/*/files/**/*.stl").size

    writes = 0
    spy = Module.new { define_method(:write_index) { |entries| (writes += 1) && super(entries) } }
    DuplicateAdjudicator::StorageOperations.prepend(spy)
    start_purge(ids)
    perform_enqueued_jobs
    assert_equal 1, writes
    assert_empty SANDBOX.glob("duplicates/*/files/**/*.stl")
  end

  def test_background_purging_needs_a_valid_selection_and_an_administrator
    id = link_all(duplicate("a/1.stl", "b/1.stl")).first
    valid = {ids: [id], mode: "purge", confirm: "1"}
    [{ids: []}, {ids: ["../x"]}, {ids: id}, {mode: "restore"}, {confirm: "0"}].each do |change|
      post "#{ROOT}/purges/start", params: valid.merge(change), as: :json
      assert_response :bad_request
    end
    run = start_purge([id])
    ApplicationController.user = User.new(2)
    get "#{ROOT}/purges/status", params: {run: run}
    assert_response :not_found
    ApplicationController.user = User.new(2, admin: false)
    post "#{ROOT}/purges/start", params: valid, as: :json
    assert_response :unauthorized
    ApplicationController.user = User.new(1)
    SiteSettings.demo = true
    post "#{ROOT}/purges/start", params: valid, as: :json
    assert_response :forbidden
    perform_enqueued_jobs
    assert_equal 1, SANDBOX.glob("duplicates/*/files/**/*.stl").size
  end

  def test_restore_returns_to_the_same_view_and_reopens_the_warning
    files = duplicate("a/1.stl", "b/1.stl")
    id = link_all(files).first
    post "#{ROOT}/backups/#{id}/restore", params: {confirm: "1", view: "pending", page: "2"}
    assert_redirected_to "#{ROOT}/backups?page=2&view=pending"
    refute_equal inode(files.first), inode(files.last)
    assert_equal 2, Problem.count
  end

  def test_makes_a_linked_copy_independent
    files = duplicate("a/1.stl", "b/1.stl")
    link_all(files)
    pair = {left: files.first.public_id, right: files.last.public_id}
    post "#{ROOT}/group/#{files.first.digest}/independent?#{pair.to_query}"
    submit(css_select("form[action*='make-independent']").first)
    assert_match "The copy now has its own storage.", response.body
    refute_equal inode(files.first), inode(files.last)
  end

  def test_verifies_a_stored_file
    files = duplicate("a/1.stl", "b/1.stl")
    verify = -> { post "#{ROOT}/group/#{files.first.digest}/verify", params: {copy: files.last.public_id} }
    verify.call
    assert_match "Verified.", response.body
    File.write(files.last.full_path, "changed")
    verify.call
    assert_match "Checksum differs.", response.body
  end

  def test_thumbnails_are_made_once_and_kept_by_the_browser
    files = duplicate("a/1.png", "b/1.png", content: PIXEL)
    get ROOT
    url = css_select("[data-thumbnail]").first["data-thumbnail"]
    shrunk = 0
    with_shrink(-> { (shrunk += 1) && "small" }) do
      2.times do
        get url
        assert_equal "small", response.body
        assert_equal "image/png", response.media_type
        assert_match(/max-age=31536000.*immutable/, response.headers["Cache-Control"])
      end
      get url.sub(/v=\w+/, "v=old")
      assert_match "no-store", response.headers["Cache-Control"]
    end
    assert_equal 1, shrunk

    other = duplicate("a/2.png", "b/2.png", content: PIXEL + "2").first
    with_shrink(-> {}) { get "#{ROOT}/thumbnail/#{other.public_id}" }
    assert_equal PIXEL + "2", response.body.b
    assert_equal "image/gif", response.media_type
    assert_match "no-store", response.headers["Cache-Control"]

    ApplicationController.user = User.new(2, admin: false)
    get url
    assert_response :unauthorized
    assert_equal 2, files.size
  end

  def test_shows_the_render_that_manyfold_names_after_the_model_file
    file = duplicate("a/1.stl", "b/1.stl").first
    ModelFile.render = PIXEL
    assert_equal "stl", file.attachment_attacher.derivatives[:render].extension
    get ROOT
    get css_select("[data-thumbnail]").first["data-thumbnail"]
    assert_response :success
    assert_match %r{\Aimage/}, response.media_type
  end

  def test_files_without_a_small_preview_have_no_thumbnail
    model = duplicate("a/1.stl", "b/1.stl").first
    missing = duplicate("a/2.png", "b/2.png").first
    File.delete(missing.full_path)
    text = duplicate("a/3.png", "b/3.png", content: "<svg/>").first
    [model.public_id, missing.public_id, text.public_id, "unknown"].each do |id|
      get "#{ROOT}/thumbnail/#{id}"
      assert_response :not_found
    end
  end

  def test_assets_are_cached_only_at_their_current_version
    duplicate("a/1.stl", "b/1.stl")
    get ROOT
    assert_match "no-store", response.headers["Cache-Control"]
    [css_select("link[rel=stylesheet]").first["href"], css_select("script[src]").first["src"]].each do |url|
      get url
      assert_response :success
      assert_match(/max-age=31536000.*immutable/, response.headers["Cache-Control"])
      get url.sub(/v=\w+/, "v=old")
      assert_match "no-store", response.headers["Cache-Control"]
    end
  end

  def test_demo_mode_blocks_changes
    files = duplicate("a/1.stl", "b/1.stl")
    id = link_all(files).first
    SiteSettings.demo = true
    [ROOT, "#{ROOT}/group/#{files.first.digest}", "#{ROOT}/backups"].each do |path|
      get path
      assert_response :success
    end
    assert_select "[data-purge-form]", 0
    post "#{ROOT}/backups/#{id}/purge", params: {confirm: "1"}
    assert_response :forbidden
    decide(files, "keep")
    assert_response :forbidden
  end

  private

  def queued = css_select("[data-review-digest]").map { |row| row["data-review-digest"] }

  def page_plan(groups)
    post "#{ROOT}/page-links/plan", params: {digests: groups.map { |files| files.first.digest }, keeper_rule: "shortest"}
    css_select("[data-page-link-group]").map do |group|
      {plan: group["data-page-link-token"], targets: group.css('input[name="targets[]"]').map { |input| input["value"] }}
    end
  end

  def start_links(groups)
    post "#{ROOT}/page-links/start", params: {groups: groups, confirm: "1", acknowledge: "1"}, as: :json
    assert_response :success
    response.parsed_body["run"]
  end

  def start_purge(ids, mode: "purge")
    post "#{ROOT}/purges/start", params: {ids: ids, mode: mode, confirm: "1"}, as: :json
    assert_response :success
    response.parsed_body["run"]
  end

  def purge_status(run)
    get "#{ROOT}/purges/status", params: {run: run}
    assert_response :success
    response.parsed_body
  end

  def link_status(run)
    get "#{ROOT}/page-links/status", params: {run: run}
    assert_response :success
    response.parsed_body
  end

  def link_run(id) = DuplicateAdjudicator::LinkRun.find(DuplicateAdjudicator::ReviewStore.default(1).folder, id)

  def decide(files, kind, **params)
    snapshot = DuplicateAdjudicator::Index.new(ModelFile.joins(:model)).snapshot(files.first.digest)
    post "#{ROOT}/group/#{files.first.digest}/decision", params: {decision: kind, fingerprint: snapshot.fingerprint, **params}
  end

  def plan_links(files)
    decide(files, "prefer", preferred: files.first.public_id, preview_links: "1")
    css_select("[data-link-plan]").first
  end

  def submit(form)
    fields = form.css("input[name]").map { |input| [input["name"], input["value"]] }
    button = form.at_css("button[name]")
    fields << [button["name"], button["value"]] if button
    post form["action"], params: URI.encode_www_form(fields), headers: {"Content-Type" => "application/x-www-form-urlencoded"}
    assert_response :success
  end

  # A record from before 0.15.2 for a link that stopped before the original was saved.
  def leftover(id)
    record = SANDBOX.join("duplicates", id)
    record.join("files").glob("**/*.stl").each(&:delete)
    manifest = record.join("manifest.json")
    manifest.write(JSON.generate(JSON.parse(manifest.read).merge("state" => "pending")))
    SANDBOX.join("duplicates", ".manydupes-index.json").delete
  end

  def link_all(files)
    submit(plan_links(files))
    SANDBOX.children(false).include?(Pathname.new("duplicates")) ? SANDBOX.join("duplicates").children.select(&:directory?).map { |path| path.basename.to_s } : []
  end

  def count_link_lookups(delay: 0)
    lookups = Queue.new
    preview = DuplicateAdjudicator::StoragePreview
    original = preview.method(:all_linked?)
    silence_warnings do
      preview.define_singleton_method(:all_linked?) do |*args, **options|
        lookups << 1
        sleep delay
        original.call(*args, **options)
      end
    end
    yield
    lookups.size
  ensure
    silence_warnings { preview.define_singleton_method(:all_linked?, original) }
  end

  def with_shrink(result)
    thumbnail = DuplicateAdjudicator::Thumbnail
    original = thumbnail.instance_method(:shrink)
    silence_warnings { thumbnail.define_method(:shrink) { |_image, _format| result.call } }
    yield
  ensure
    silence_warnings { thumbnail.define_method(:shrink, original) }
  end

  def with_setting(name, value)
    previous = Reviews.public_send(name)
    Reviews.public_send("#{name}=", value)
    yield
  ensure
    Reviews.public_send("#{name}=", previous)
  end

  def with_constant(owner, name, value)
    previous = owner.send(:remove_const, name)
    owner.const_set(name, value)
    yield
  ensure
    owner.send(:remove_const, name)
    owner.const_set(name, previous)
  end
end
