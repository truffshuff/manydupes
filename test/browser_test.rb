# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/manyfold_app"
require "capybara/cuprite"
require "capybara/minitest"

Capybara.app = ManyfoldApp
Capybara.server = :puma, {Silent: true}
Capybara.default_max_wait_time = 5
# Machines without a mouse, such as CI runners, report a touch screen. Choose the pointer type for each driver.
{chrome: {hover: 2, pointer: 4}, touch: {hover: 1, pointer: 2}}.each do |name, type|
  Capybara.register_driver(name) do |app|
    options = {"blink-settings" => "primaryHoverType=#{type[:hover]},availableHoverTypes=#{type[:hover]}," \
      "primaryPointerType=#{type[:pointer]},availablePointerTypes=#{type[:pointer]}"}
    options["no-sandbox"] = nil if ENV["CI"]
    Capybara::Cuprite::Driver.new(app, js_errors: true, window_size: [1400, 1000], process_timeout: 30, browser_options: options)
  end
end
Capybara.default_driver = :chrome

class BrowserTest < Minitest::Test
  include Capybara::DSL
  include Capybara::Minitest::Assertions
  include LibraryFixtures

  Reviews = DuplicateAdjudicator::ReviewsController
  ROOT = "/duplicate_adjudicator"

  def setup
    super
    ActionController::Base.allow_forgery_protection = true
    @link_seconds = Reviews.link_seconds
  end

  def teardown
    Reviews.link_seconds = @link_seconds
    Capybara.reset_sessions!
  end

  def test_keeping_all_copies_moves_to_the_next_group
    duplicate("a/first.stl", "b/first.stl", content: "x" * 3000)
    duplicate("a/second.stl", "b/second.stl", content: "x" * 2000)
    visit ROOT
    assert_text "About 2 groups to review"
    open_group "first.stl"
    click_button "Keep all copies"
    assert_no_selector ".da-group", text: "first.stl"
    assert_selector "[data-queue-notice]", text: "first.stl · Kept all copies and acknowledged 2 Manyfold warnings."
    assert_match "second.stl", evaluate_script("document.activeElement.textContent")
    assert_text "About 1 group to review"
    assert_equal 2, Problem.including_ignored.where(ignored: true).count
  end

  def test_review_later_keeps_the_group_in_the_queue
    duplicate("a/first.stl", "b/first.stl")
    visit ROOT
    open_group "first.stl"
    click_button "Review later"
    assert_selector "[data-queue-notice]", text: "Saved for later."
    assert_selector ".da-group:not([open])", text: "first.stl"
  end

  def test_finished_groups_are_replaced_until_the_queue_is_empty
    30.times { |i| duplicate("a/#{i}.stl", "b/#{i}.stl", content: "x" * (i + 1)) }
    visit ROOT
    assert_selector ".da-group", count: 24
    select "Keep all copies", from: "Keeper rule"
    click_button "Keep all copies and acknowledge warnings"
    assert_selector ".da-group", count: 6
    assert_text "Kept all copies in 24 groups."
    click_button "Keep all copies and acknowledge warnings"
    assert_text "No more groups need review."
    assert_equal 0, Problem.count
  end

  def test_keeps_every_group_on_a_large_page
    60.times { |i| duplicate("a/#{i}.stl", "b/#{i}.stl", content: "x" * (i + 1)) }
    visit ROOT
    select "50", from: "Groups per page"
    assert_selector ".da-group", count: 50
    visit ROOT
    assert_selector ".da-group", count: 50
    select "Keep all copies", from: "Keeper rule"
    click_button "Keep all copies and acknowledge warnings"
    assert_text "Kept all copies in 50 groups. Acknowledged 100 Manyfold warnings"
    assert_selector ".da-group", count: 10
    assert_equal 20, Problem.count
  end

  def test_reviewing_a_page_pauses_the_background_link_check
    30.times { |i| duplicate("a/#{i}.stl", "bb/#{i}.stl", content: "x" * (i + 1)) }
    visit "#{ROOT}?per_page=50"
    assert_selector ".da-group[data-link-checked]", count: 30
    execute_script(<<~JS)
      for (const row of document.querySelectorAll("[data-review-digest]")) delete row.dataset.linkChecked;
      const original = window.fetch;
      window.requests = [];
      window.fetch = (url, options) => {
        window.requests.push(String(url).match(/queue-links|plan/)?.[0]);
        return original(url, options);
      };
    JS
    click_button "Review page link plan"
    assert_text "Checked 30 groups. 30 groups can link copies."
    assert_selector ".da-group[data-link-checked]", count: 30
    assert_equal %w[plan plan queue-links queue-links], evaluate_script("window.requests").compact
  end

  def test_loads_a_few_thumbnails_at_a_time_and_only_near_the_screen
    60.times { |i| duplicate("a/#{i}.png", "b/#{i}.png", content: PIXEL + "x" * i) }
    active = most = served = 0
    lock = Mutex.new
    spy = Module.new do
      define_method(:thumbnail) do
        lock.synchronize { most = [most, active += 1].max and served += 1 }
        sleep 0.03
        super()
      ensure
        lock.synchronize { active -= 1 }
      end
    end
    Reviews.prepend(spy)
    visit "#{ROOT}?per_page=100"
    assert_selector ".da-group:first-child .da-thumbnail[src]"
    sleep 1.5
    assert_operator most, :<=, 4
    assert_operator served, :<, 50
    page.scroll_to(find(".da-group:last-child"), align: :center)
    assert_selector ".da-group:last-child .da-thumbnail[src]"
  end

  def test_shows_renders_of_models_and_a_label_when_a_picture_fails
    duplicate("a/1.stl", "b/1.stl", content: "x" * 50)
    ModelFile.render = PIXEL
    duplicate("a/2.png", "b/2.png", content: "not a picture")
    visit ROOT
    assert_selector ".da-group", text: "2.png"
    assert_selector ".da-file-type", text: "PNG", count: 1
    assert_no_selector ".da-file-type", text: "STL"
    width = -> { evaluate_script("document.querySelector('img.da-thumbnail').naturalWidth") }
    50.times { width.call.zero? ? sleep(0.1) : break }
    assert_equal 1, width.call
  end

  def test_says_when_the_totals_could_not_be_loaded
    duplicate("a/1.stl", "b/1.stl")
    failing = true
    Reviews.before_action(-> { head :gateway_timeout if failing }, only: :summary)
    visit ROOT
    assert_text "Could not count the groups."
    assert_selector ".da-group", count: 1
  ensure
    failing = false
  end

  def test_reviewing_before_any_group_has_loaded_waits_for_them
    groups = (1..60).map { |i| duplicate("a/#{i}.stl", "bb/#{i}.stl", content: "x" * i, warnings: false) }
    store = DuplicateAdjudicator::ReviewStore.new(ENV.fetch("DUPLICATE_ADJUDICATOR_REVIEW_ROOT"), 1)
    index = DuplicateAdjudicator::Index.new(ModelFile.joins(:model))
    groups.drop(1).each do |files|
      digest = files.first.digest
      store.update(digest, index.snapshot(digest).fingerprint) { |state| state["decision"] = {"type" => "reviewed"} }
    end
    previous = Reviews.first_scan_seconds
    Reviews.first_scan_seconds = 0
    gate = Queue.new
    Reviews.before_action(-> { gate.pop if params[:refill] }, only: :index)
    visit ROOT
    assert_no_selector ".da-group"
    click_button "Review page link plan"
    assert_text "Looking for groups that still need review"
    gate.close
    assert_text "Checked 1 group. 1 group can link copies."
  ensure
    gate&.close
    Reviews.first_scan_seconds = previous if previous
  end

  def test_reports_what_finished_when_a_large_page_stops_partway
    30.times { |i| duplicate("a/#{i}.stl", "b/#{i}.stl", content: "x" * (i + 1)) }
    visit "#{ROOT}?per_page=50"
    assert_selector ".da-group", count: 30
    fail_after_first("page-links/keep")
    select "Keep all copies", from: "Keeper rule"
    click_button "Keep all copies and acknowledge warnings"
    assert_text "Kept all copies in 24 groups. Acknowledged 48 Manyfold warnings"
    assert_text "Stopped before finishing the page. Could not acknowledge warnings (HTTP 504)."
    assert_selector ".da-group", count: 6
    assert_equal 12, Problem.count
  end

  def test_keeps_the_finished_part_of_a_large_plan
    30.times { |i| duplicate("a/#{i}.stl", "bb/#{i}.stl", content: "x" * (i + 1)) }
    visit "#{ROOT}?per_page=50"
    fail_after_first("page-links/plan")
    click_button "Review page link plan"
    assert_text "This plan covers the first 24 of 30 groups."
    assert_text "24 copies selected in 24 groups"
  end

  # The first request covers only groups that are already linked, and the second has the copies to link.
  def test_combines_the_plans_of_a_large_page
    linked = (31..56).map { |i| duplicate("a/#{i}.stl", "bb/#{i}.stl", content: "x" * i) }
    linked.each do |keeper, copy|
      File.unlink(copy.full_path)
      File.link(keeper.full_path, copy.full_path)
    end
    separate = (1..4).map { |i| duplicate("a/#{i}.stl", "bb/#{i}.stl", content: "x" * i) }
    visit "#{ROOT}?per_page=50"
    assert_selector ".da-group", count: 30
    click_button "Review page link plan"
    assert_text "Checked 30 groups. 4 groups can link copies."
    assert_text "In 26 groups with zero eligible copies, acknowledge 52 Manyfold warnings and 0 copies without a warning."
    assert_text "4 copies selected in 4 groups"
    assert_selector "[data-page-link-group]", count: 30
    click_button "Acknowledge groups with no link targets"
    assert_text "Acknowledged 52 Manyfold warnings"
    assert_selector ".da-group", count: 4
    click_button "Link checked copies and keep backups"
    assert_text "Finished linking 4 selected groups. 4 linked."
    separate.each { |files| assert_equal 1, files.map { |file| inode(file) }.uniq.size }
    assert_text "No more groups need review."
  end

  def test_links_a_group_over_several_requests_without_more_clicks
    Reviews.link_seconds = 0
    files = duplicate(*("a".."e").map { |name| "#{name}/1.stl" })
    visit ROOT
    open_group "1.stl"
    first(:button, "Choose as keeper").click
    assert_text "4 copies eligible to link"
    click_button "Link selected copies and keep backups"
    assert_text "4 linked"
    assert_no_button "Continue linking"
    assert_equal 1, files.map { |file| inode(file) }.uniq.size
    assert_selector ".da-batch-results a", text: "View saved original", count: 4
    click_link "Review and purge saved originals"
    assert_button "Purge selected", disabled: true
    visit ROOT
    find("[data-queue-summary] a", text: "Review and purge").click
    assert_selector "h1", text: "Saved originals"
    assert_selector ".da-backup", count: 4
  end

  def test_links_a_page_over_several_requests
    Reviews.link_seconds = 0
    first = duplicate("a/1.stl", "bb/1.stl", "cc/1.stl", content: "x" * 9000)
    second = duplicate("a/2.stl", "bb/2.stl", content: "x" * 5000)
    visit ROOT
    click_button "Review page link plan"
    assert_text(/3 copies selected in 2 groups\. Frees up to .* once you purge the saved originals\./)
    click_button "Link checked copies and keep backups"
    assert_text "Finished linking 2 selected groups. 3 linked."
    assert_link "Review and purge saved originals"
    [first, second].each { |files| assert_equal 1, files.map { |file| inode(file) }.uniq.size }
    assert_text "No more groups need review."
  end

  def test_linking_goes_on_after_leaving_the_page
    files = duplicate("a/1.stl", "bb/1.stl")
    gate = Queue.new
    hold_linking(gate)
    visit ROOT
    click_button "Review page link plan"
    click_button "Link checked copies and keep backups"
    assert_text "You can lock your computer"
    visit "/problems"
    gate.close
    50.times { (files.map { |file| inode(file) }.uniq.size == 1) ? break : sleep(0.1) }
    assert_equal 1, files.map { |file| inode(file) }.uniq.size
    visit ROOT
    assert_text "Finished linking 1 selected group. 1 linked."
    visit ROOT
    assert_no_text "Finished linking"
  ensure
    gate&.close
  end

  def test_says_that_linking_continues_when_signed_out
    files = duplicate("a/1.stl", "bb/1.stl")
    gate = Queue.new
    hold_linking(gate)
    visit ROOT
    click_button "Review page link plan"
    click_button "Link checked copies and keep backups"
    assert_button "Stop linking"
    ApplicationController.user = nil
    assert_text "You have been signed out. Linking continues on the server."
    gate.close
    50.times { (files.map { |file| inode(file) }.uniq.size == 1) ? break : sleep(0.1) }
    assert_equal 1, files.map { |file| inode(file) }.uniq.size
  ensure
    gate&.close
  end

  def test_purges_selected_and_then_all_backups
    link_through_browser
    visit "#{ROOT}/backups"
    assert_button "Purge selected", disabled: true
    first("[data-purge-choice]").check
    assert_text "1 backup selected"
    check "Permanently delete the selected originals"
    click_button "Purge selected"
    assert_selector ".da-backup", count: 2
    assert_equal 2, saved_originals.size

    File.write(saved_originals.first, "damaged")
    check "Select all on this page"
    check "Permanently delete the selected originals"
    click_button "Purge selected"
    assert_text "Purged 1 backup"
    assert_text "1 backup kept."
    assert_selector "[data-purge-errors] li", count: 1
    assert_equal 1, saved_originals.size
  end

  def test_purging_goes_on_after_leaving_the_page
    link_through_browser
    gate = Queue.new
    purger = Module.new { define_method(:finish) { |records| gate.pop || super(records) } }
    DuplicateAdjudicator::BackupPurger.prepend(purger)
    visit "#{ROOT}/backups"
    check "Select all on this page"
    check "Permanently delete the selected originals"
    click_button "Purge selected"
    assert_text "You can lock your computer"
    assert_button "Stop"
    assert_button "Purge selected", disabled: true
    visit "/problems"
    gate.close
    50.times { saved_originals.empty? ? break : sleep(0.1) }
    assert_empty saved_originals
    visit "#{ROOT}/backups"
    assert_text "Purged 3 backups"
    visit "#{ROOT}/backups"
    assert_no_text "Purged 3 backups"
  ensure
    gate&.close
  end

  def test_saved_originals_open_by_themselves_when_their_list_is_missing
    link_through_browser
    operations = DuplicateAdjudicator::StorageOperations
    root = operations.new([]).root
    root.join(".manydupes-index.json").delete
    slow = true
    operations.prepend(Module.new { define_method(:listed_batch) { |id| super(id).tap { sleep(1) if slow } } })
    readers = operations.send(:remove_const, :READERS)
    operations.const_set(:READERS, 1)
    seconds = Reviews.send(:remove_const, :BACKUP_LISTING_SECONDS)
    Reviews.const_set(:BACKUP_LISTING_SECONDS, 0.5)
    File.open(root.join(".adjudicator.lock"), "r+") do |lock|
      lock.flock(File::LOCK_EX)
      visit "#{ROOT}/backups"
      assert_text "1 of 3 read"
      assert_no_button "Purge selected"
      assert_text "Waiting to be purged (3)", wait: 10
      assert_text "Purge selected"
    end
  ensure
    slow = false
    {operations => [:READERS, readers], Reviews => [:BACKUP_LISTING_SECONDS, seconds]}.each do |owner, (name, value)|
      next unless value
      owner.send(:remove_const, name)
      owner.const_set(name, value)
    end
  end

  def test_selects_backups_on_every_page
    link_through_browser
    previous = Reviews.send(:remove_const, :BACKUPS_PER_PAGE)
    Reviews.const_set(:BACKUPS_PER_PAGE, 1)
    visit "#{ROOT}/backups"
    assert_selector ".da-backup", count: 1
    check "Select all 3 matching backups"
    assert_text "3 backups selected"
    check "Permanently delete the selected originals"
    click_button "Purge selected"
    assert_text "Purged 3 backups"
    assert_empty saved_originals
  ensure
    Reviews.send(:remove_const, :BACKUPS_PER_PAGE)
    Reviews.const_set(:BACKUPS_PER_PAGE, previous)
  end

  def test_menus_close_and_copies_can_be_acknowledged_one_at_a_time
    duplicate("a/1.txt", "b/1.txt", warnings: false)
    visit ROOT
    open_group "1.txt"
    menus = all(".da-copy [data-menu] > summary")
    menus.last.click
    assert_button "Acknowledge copy", count: 1
    menus.first.click
    assert_selector "[data-menu][open]", count: 1
    find("[data-menu][open] summary").send_keys(:escape)
    assert_no_selector "[data-menu][open]"
    all(".da-copy [data-menu] > summary").first.click
    click_button "Acknowledge copy"
    assert_text "1 of 2 copies acknowledged"
    assert_selector "[data-copy-warning-status]", text: "Copy acknowledged", count: 1
  end

  def test_folders_load_when_the_filters_are_used
    duplicate("Sets/a/1.stl", "Other/1.stl")
    visit ROOT
    assert_selector "#folder option", visible: :all, count: 1
    find("#folder").hover
    assert_selector "#folder option", visible: :all, text: "Sets"
    select "Sets", from: "Folder"
    assert_current_path(/folder=Sets/)
    assert_selector ".da-group", count: 1
  end

  def test_folders_load_right_away_on_a_touch_screen
    duplicate("Sets/a/1.stl", "Other/1.stl")
    Capybara.using_driver(:touch) do
      visit ROOT
      assert_selector "#folder option", visible: :all, text: "Sets"
    end
  end

  def test_works_on_a_narrow_screen_without_sideways_scrolling
    duplicate("a/very/long/folder/name/for/a/model/that/keeps/going/1.png", "b/1.png")
    page.current_window.resize_to(390, 844)
    visit ROOT
    open_group "1.png"
    assert_button "Choose as keeper", count: 2
    assert_operator evaluate_script("document.documentElement.scrollWidth"), :<=, 390
  ensure
    page.current_window.resize_to(1400, 1000)
  end

  def test_clears_records_with_nothing_saved
    link_through_browser
    records = SANDBOX.join("duplicates").children.select { |path| path.directory? }
    records.first(2).each do |record|
      record.join("files").glob("**/*.stl").each(&:delete)
      manifest = record.join("manifest.json")
      manifest.write(JSON.generate(JSON.parse(manifest.read).merge("state" => "pending")))
    end
    SANDBOX.join("duplicates", ".manydupes-index.json").delete
    visit "#{ROOT}/backups?view=attention"
    assert_text "Clear records where linking stopped"
    check "Select all on this page"
    assert_text "2 records selected"
    check "Remove the selected records"
    click_button "Clear selected"
    assert_text "Cleared 2 records."
    assert_no_selector ".da-backup"
    assert_equal 1, saved_originals.size
    assert_equal 1, SANDBOX.join("duplicates").children.count(&:directory?)
  end

  def test_hides_bulk_clearing_when_nothing_on_the_page_can_be_cleared
    link_through_browser
    record = SANDBOX.join("duplicates").children.find(&:directory?)
    manifest = record.join("manifest.json")
    batch = JSON.parse(manifest.read)
    manifest.write(JSON.generate(batch.merge("state" => "pending")))
    SANDBOX.join("duplicates", ".manydupes-index.json").delete
    target = SANDBOX.join(batch.fetch("target"))
    target.delete
    target.write("replaced")
    visit "#{ROOT}/backups?view=attention"
    assert_text "keep or delete it yourself"
    assert_no_text "Clear records where linking stopped"
    assert_no_selector "[data-purge-choice]"
  end

  private

  def open_group(name)
    find(".da-group > summary", text: name).click
    assert_selector ".da-group[open] [data-comparison]"
  end

  # Lets one request to this path through, then answers like a proxy that timed out.
  def fail_after_first(path)
    execute_script(<<~JS, path)
      const path = arguments[0];
      const original = window.fetch;
      let calls = 0;
      window.fetch = (url, options) => String(url).includes(path) && ++calls > 1
        ? Promise.resolve(new Response("<html>", { status: 504 })) : original(url, options);
    JS
  end

  # Background linking waits until the gate is closed.
  def hold_linking(gate)
    DuplicateAdjudicator::PageLinker.prepend(Module.new { define_method(:link) { |groups| gate.pop || super(groups) } })
  end

  def link_through_browser
    duplicate("a/1.stl", "bb/1.stl", "cc/1.stl", "dd/1.stl")
    visit ROOT
    click_button "Review page link plan"
    click_button "Link checked copies and keep backups"
    assert_text "3 linked"
  end

  def saved_originals = SANDBOX.glob("duplicates/*/files/**/*.stl")
end
