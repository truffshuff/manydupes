# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/manyfold_app"
require "rails/test_help"

class ControllerTest < ActionDispatch::IntegrationTest
  include LibraryFixtures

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
    assert_nil response.parsed_body["purge"]
    link_all(duplicate("a/4.stl", "b/4.stl"))
    duplicate("a/5.stl", "b/5.stl")
    with_constant(DuplicateAdjudicator::Index, :GROUPS_PER_PAGE, 1) { get "#{ROOT}/summary" }
    assert_equal "2 pages", response.parsed_body["pages"]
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

  def test_a_page_plan_totals_savings_and_returns_unfinished_copies
    files = duplicate("a/1.stl", "bb/1.stl", "cc/1.stl")
    post "#{ROOT}/page-links/plan", params: {digests: [files.first.digest], keeper_rule: "shortest"}
    assert_match(/Frees up to .* once you purge the saved originals/, response.body)
    group = css_select("[data-page-link-group]").first
    targets = css_select('input[name="targets[]"]').map { |input| input["value"] }
    apply = ->(ids) { post "#{ROOT}/page-links/apply", params: {plan: group["data-page-link-token"], confirm: "1", acknowledge: "1", targets: ids} }
    with_setting(:link_seconds, 0) { apply.call(targets) }
    assert_equal [targets.last], response.parsed_body["remaining"]
    apply.call(response.parsed_body["remaining"])
    assert_empty response.parsed_body["remaining"]
    assert response.parsed_body["linked"]
    assert_equal 1, files.map { |file| inode(file) }.uniq.size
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
    get "#{ROOT}/summary"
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
