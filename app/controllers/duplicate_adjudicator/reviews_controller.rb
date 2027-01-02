# frozen_string_literal: true

require "openssl"

module DuplicateAdjudicator
  class ReviewsController < ::ApplicationController
    SCAN_ROWS = 480
    MAX_SCAN_ROWS = 48_000
    SCAN_SLICE = 48
    # Most groups to send for one refill. The browser asks again until its page is full.
    REFILL_GROUPS = 240
    PAGE_SIZE_COOKIE = :manydupes_groups_per_page
    # Linking a large page takes a while. Every group is checked again before its files change.
    PAGE_PLAN_LIFETIME = 12.hours
    BACKUPS_PER_PAGE = 50
    # Views group records by their saved state. Only the records shown are checked on disk.
    BACKUP_VIEWS = {
      "pending" => %w[linked detached],
      "attention" => %w[pending],
      "finished" => %w[restored purged]
    }.freeze
    BACKUP_AGES = [7, 30, 90].freeze
    # Time allowed to look at every record in Needs attention for its summary.
    class_attribute :attention_report_seconds, default: 15, instance_writer: false, instance_predicate: false
    ASSETS = {"theme.css" => "text/css", "review.js" => "application/javascript", "backups.js" => "application/javascript"}
      .to_h { |name, mime| [name, {mime: mime, body: Engine.root.join("lib/duplicate_adjudicator", name).read}] }
      .each_value { |asset| asset[:version] = Digest::SHA256.hexdigest(asset[:body]).first(16) }.freeze
    PAGE_KEEPERS = {
      "shortest" => "Shortest path",
      "left" => "First listed copy",
      "right" => "Second listed copy",
      "folders" => "Fewest folders",
      "alphabetical" => "Alphabetical path"
    }.freeze

    # Time allowed for one request to look for unfinished groups or link copies. The browser asks for the rest.
    class_attribute :first_scan_seconds, default: 2, instance_writer: false, instance_predicate: false
    class_attribute :refill_scan_seconds, default: 8, instance_writer: false, instance_predicate: false
    class_attribute :link_seconds, default: 20, instance_writer: false, instance_predicate: false

    # These GETs serve fixed scripts from the plugin package. Verification POSTs use Rails CSRF protection.
    skip_forgery_protection only: [:script, :backups_script]

    before_action :authenticate_admin_user!
    before_action :private_response
    before_action :require_html, only: [:index, :show, :verify, :storage, :warnings, :link_copies, :backups, :restore_copy, :decision, :import_reviews, :independent, :make_independent]

    helper_method :queue_url, :group_url, :verify_url, :asset_url, :core_routes, :roles_for,
      :native_file_url, :review_namespace, :group_action_url, :backups_url, :backup_action_url, :review_import_url,
      :queue_links_url, :copy_label, :native_duplicate_warnings_url, :native_warning_status, :page_link_url, :folders_url,
      :summary_url, :thumbnail_url, :queue_label, :backup_time, :reclaimable_bytes

    def index
      @title = t("manydupes.name")
      set_filters
      remember_page_size
      refill = params[:refill] == "1" && @review_view.nil?
      @queue_entry_after = refill ? queue_cursor(params[:queue_after]) : @after
      if @review_view.nil?
        load_pending_groups(after: @after, size: refill ? [@page_size, REFILL_GROUPS].min : @page_size, check_links: refill,
          seconds: refill ? refill_scan_seconds : first_scan_seconds)
      else
        rows = inventory.rows(**queue_filters, after: @after, sort: @sort, limit: @page_size + 1)
        @groups = inventory.load_examples(rows.first(@page_size))
        load_queue_states(@groups)
        @next_page = rows[@page_size - 1].cursor(@sort) if rows.size > @page_size
      end
      render partial: "queue_refill", layout: false if refill
    end

    def summary
      authorize ::Library, :index?
      set_filters
      rows = inventory.rows(**queue_filters, sort: "checksum", acknowledged: acknowledged_warnings, always: later_digests)
      finished = finished_reviews(rows)
      rows = rows.reject { |row| finished.include?(row.digest) }
      purge = begin
        storage_operations.pending_bytes(storage_operations.batches)
      rescue StorageOperations::Error
        0
      end
      pages = rows.size.ceildiv(@page_size)
      render json: {
        groups: t("manydupes.summary.groups", count: rows.size, number: helpers.number_with_delimiter(rows.size)),
        pages: (t("manydupes.summary.pages", count: pages, number: helpers.number_with_delimiter(pages)) if pages.positive?),
        savings: (t("manydupes.summary.savings", size: helpers.number_to_human_size(rows.sum(&:savings))) if rows.any?),
        purge: (t("manydupes.summary.review_purge", size: helpers.number_to_human_size(purge)) if purge.positive?)
      }
    end

    def folders
      authorize ::Library, :index?
      set_filters
      models = @library ? visible_models.where(library_id: @library.id) : visible_models
      render json: Index.folder_choices(models.distinct.pluck(:path), @folder)
    end

    def queue_links
      authorize ::Library, :index?
      requested = params[:digests]
      unless requested.is_a?(Array) && requested.size.between?(1, Index::GROUPS_PER_REQUEST) &&
          requested.all? { |digest| checksum(digest) }
        return head :bad_request
      end

      set_filters
      snapshots = inventory.snapshots(requested.uniq)
      statuses = snapshots.transform_values do |snapshot|
        {fingerprint: snapshot.fingerprint, linked: queue_group_linked?(snapshot)}
      end
      render json: statuses
    end

    def page_link_plan
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      return head :not_acceptable unless request.format.html?

      digests = params[:digests]
      rule = params[:keeper_rule]
      unless digests.is_a?(Array) && digests.size.between?(1, Index::GROUPS_PER_REQUEST) &&
          digests.all? { |digest| checksum(digest) } && PAGE_KEEPERS.key?(rule)
        return head :bad_request
      end

      set_filters
      @page_link_rule = PAGE_KEEPERS.fetch(rule)
      @restore_root = storage_operations.root
      snapshots = inventory.snapshots(digests.uniq)
      copies = snapshots.values.flat_map(&:copies)
      records = inventory.records(copies, digest: snapshots.keys)
      warnings_by_copy = duplicate_warnings.where(problematic_id: copies.map(&:id))
        .pluck(:problematic_id, :id, :ignored, :in_progress).group_by(&:first)
      acknowledgment_groups = {}
      @page_link_plan = digests.uniq.map do |digest|
        snapshot = snapshots[digest]
        next({digest: digest, problem: "This group no longer has two indexed copies."}) unless snapshot && snapshot.copies.size > 1

        copy = page_keeper(digest, snapshot, rule)
        keeper = records[copy.id]
        next({digest: digest, problem: "The keeper changed. Reload the queue."}) unless keeper&.digest == digest

        targets = snapshot.copies.reject { |candidate| candidate.id == copy.id }
        entries = batch_preview_entries(targets, keeper: keeper, records: records)
        fingerprints = batch_fingerprints(entries)
        token = if fingerprints.any?
          storage_verifier.generate({"context" => [current_user.id.to_s, digest, copy.public_id, snapshot.fingerprint],
            "targets" => fingerprints}, purpose: "page-link-copies", expires_in: PAGE_PLAN_LIFETIME)
        end
        if fingerprints.empty?
          warning_ids = snapshot.copies.flat_map do |item|
            warnings_by_copy.fetch(item.id, []).filter_map { |_, id, ignored, in_progress| id if ignored == false && in_progress == false }
          end
          unwarned = snapshot.copies.reject { |item| warnings_by_copy.key?(item.id) }.map(&:public_id)
          if unwarned.any?
            saved = saved_review(digest, snapshot)
            unwarned -= saved.fetch("copies") if saved && saved["fingerprint"] == snapshot.fingerprint
          end
          if warning_ids.any? || unwarned.any?
            acknowledgment_groups[digest] = {"keeper" => copy.public_id, "fingerprint" => snapshot.fingerprint,
              "warnings" => warning_ids, "copies" => unwarned}
          end
        end
        {digest: digest, keeper: copy, entries: entries, token: token}
      end
      if acknowledgment_groups.any?
        @page_acknowledgment_groups = acknowledgment_groups.size
        @page_warning_count = acknowledgment_groups.values.sum { |group| group.fetch("warnings").size }
        @page_unwarned_count = acknowledgment_groups.values.sum { |group| group.fetch("copies").size }
        @page_warning_token = storage_verifier.generate({"account" => current_user.id.to_s, "groups" => acknowledgment_groups},
          purpose: "acknowledge-page-warnings", expires_in: PAGE_PLAN_LIFETIME)
      end
      render partial: "page_link_plan", layout: false
    rescue StorageOperations::Error => error
      @page_link_error = error.message
      render partial: "page_link_plan", layout: false
    end

    def apply_page_links
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?

      plan = storage_verifier.verified(params[:plan].to_s, purpose: "page-link-copies")
      unless params[:confirm] == "1" && plan.is_a?(Hash) && plan["context"].first == current_user.id.to_s
        return render json: {error: "The page plan expired. Review a new plan."}, status: :conflict
      end

      _, @digest, keeper_id, fingerprint = plan.fetch("context")
      fingerprints = plan.fetch("targets")
      selected = params[:targets]
      unless selected.is_a?(Array) && selected.any? && selected.size <= fingerprints.size &&
          selected.all? { |id| fingerprints.key?(id) }
        return render json: {error: "Choose eligible copies from this plan."}, status: :bad_request
      end

      set_filters
      @snapshot = inventory.snapshot(@digest)
      keeper_copy = @snapshot.copies.find { |copy| copy.public_id == keeper_id }
      unless keeper_copy && @snapshot.fingerprint == fingerprint
        return render json: {error: "The indexed copies changed. Review a new plan for this group."}, status: :conflict
      end

      keeper = inventory.records([keeper_copy], digest: @digest)[keeper_copy.id]
      unless keeper
        return render json: {error: "The keeper is no longer available."}, status: :conflict
      end

      @copy_by_id = @snapshot.copies.index_by(&:id)
      selected = selected.to_set
      targets = @snapshot.copies.select { |copy| selected.include?(copy.public_id) }
      remaining = apply_batch_plan(keeper, targets, fingerprints, acknowledge: params[:acknowledge] == "1")
      refresh_link_completion
      results = @batch_results.map do |entry|
        {copy: copy_label(entry.fetch(:copy)), status: entry.fetch(:status), message: entry[:message],
         backup_url: entry[:id] && backups_url(record: entry[:id])}
      end
      if @batch_results.any? { |entry| [:linked, :shared, :attention].include?(entry[:status]) }
        save_page_keeper(keeper_copy)
      end
      render json: {results: results, fingerprint: fingerprint, linked: @link_complete,
                    progress: @group_copy_progress, review: saved_review(@digest, @snapshot),
                    remaining: remaining.map(&:public_id),
                    notice: [@review_feedback, @copy_review_error].compact.join(" ").presence}
    end

    def acknowledge_page_warnings
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?

      plan = storage_verifier.verified(params[:plan].to_s, purpose: "acknowledge-page-warnings")
      unless params[:confirm] == "1" && plan.is_a?(Hash) && plan["account"] == current_user.id.to_s
        return render json: {error: "The page plan expired. Review a new plan."}, status: :conflict
      end

      set_filters
      groups = plan.fetch("groups")
      snapshots = inventory.snapshots(groups.keys)
      records = inventory.records(snapshots.values.flat_map(&:copies), digest: snapshots.keys)
      outcomes = groups.to_h do |digest, group|
        snapshot = snapshots[digest]
        [digest, acknowledge_zero_eligible_group(digest, group, snapshot, records)]
      end
      render json: {groups: outcomes}
    rescue StorageOperations::Error => error
      render json: {error: error.message}, status: :unprocessable_content
    end

    def keep_page_copies
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?

      groups = params[:groups]
      unless groups.is_a?(ActionController::Parameters) && groups.keys.size.between?(1, Index::GROUPS_PER_REQUEST) &&
          groups.each_pair.all? { |digest, fingerprint| checksum(digest) && fingerprint.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(fingerprint) }
        return render json: {error: "Reload the queue before reviewing this page."}, status: :bad_request
      end

      set_filters
      outcomes = groups.keys.to_h do |digest|
        [digest, acknowledge_page_group(digest, groups.fetch(digest), keep: true)]
      end
      render json: {groups: outcomes}
    end

    def show
      authorize ::Library, :index?
      return head :not_found unless load_group

      render_comparison
    end

    def verify
      authorize ::Library, :index?
      return head :not_found unless load_group

      file = file_choice(params[:copy])
      return head :not_found unless file

      @verification = {id: file.id, result: Verification.call(file, @digest)}
      render_comparison
    end

    def storage
      authorize ::Library, :index?
      return head :not_found unless load_group

      return head :forbidden if ::SiteSettings.demo_mode_enabled?

      prepare_group_plan
      render_comparison
    end

    def link_copies
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      return head :not_found unless load_group

      payload = storage_verifier.verified(params[:plan].to_s, purpose: "link-copies")
      keeper = @records[@preferred_copy&.id]
      unless params[:confirm] == "1" && payload.is_a?(Hash) && keeper && payload["context"] == group_storage_context(@preferred_copy)
        @storage_error = "This confirmation expired or the comparison changed. Review the hard-link plan again."
        return render_comparison
      end

      fingerprints = payload.fetch("targets")
      selected = params[:targets]
      unless selected.is_a?(Array) && selected.any? && selected.size <= fingerprints.size &&
          selected.all? { |id| fingerprints.key?(id) }
        prepare_group_plan
        @storage_error ||= "Select at least one eligible copy from the reviewed plan."
        return render_comparison
      end

      selected = selected.to_set
      targets = @snapshot.copies.select { |copy| selected.include?(copy.public_id) }
      earlier = earlier_link_results
      remaining = apply_batch_plan(keeper, targets, fingerprints, acknowledge: params[:acknowledge] == "1")
      refresh_link_completion
      @batch_results = earlier + @batch_results
      if remaining.any?
        @link_continuation = {plan: params[:plan], targets: remaining.map(&:public_id), acknowledge: params[:acknowledge],
                              results: link_results_token, done: @batch_results.size, total: @batch_results.size + remaining.size}
      else
        finished = @batch_results.map { |entry| entry.fetch(:copy).public_id }.to_set
        @batch_results.concat(@snapshot.copies.filter_map do |copy|
          {copy: copy, status: :skipped} if fingerprints.key?(copy.public_id) && !finished.include?(copy.public_id)
        end)
      end
      render_comparison
    rescue StorageOperations::Error => error
      @storage_error = error.message
      render_comparison
    end

    def independent
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      return head :not_found unless load_group

      @independent_plan = storage_operations.independent_plan(@left, @right)
      @independent_token = storage_verifier.generate(
        {"context" => storage_context, "fingerprint" => @independent_plan.fingerprint},
        purpose: "make-independent", expires_in: 15.minutes
      )
      render_comparison
    rescue StorageOperations::Error => error
      @storage_error = error.message
      render_comparison
    end

    def make_independent
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      return head :not_found unless load_group

      plan = storage_verifier.verified(params[:plan].to_s, purpose: "make-independent")
      unless params[:confirm] == "1" && plan.is_a?(Hash) && plan["context"] == storage_context
        @storage_error = "The plan expired or the comparison changed. Review the independent copy again."
        return render_comparison
      end

      storage_operations.make_independent(@left, @right, digest: @digest, fingerprint: plan.fetch("fingerprint"))
      @storage_feedback = "The copy now has its own storage."
      @link_complete = false
      render_comparison
    rescue StorageOperations::Error => error
      @storage_error = error.message
      render_comparison
    end

    def backups
      authorize ::Library, :index?
      load_backups
    end

    def restore_copy
      finish_backup(:restore)
    end

    def purge_backup
      finish_backup(:purge)
    end

    def clear_backup
      finish_backup(:clear)
    end

    def warnings
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      return head :not_found unless load_group

      action = params[:warning_action]
      return head :bad_request unless %w[acknowledge reopen].include?(action)

      ignore = action == "acknowledge"
      native_only = params[:native_only] == "1"
      return head :bad_request if native_only && (!ignore || params.key?(:copy))

      outcome = ::ModelFile.transaction do
        current = inventory.snapshot(@digest, lock: true)
        next :stale unless current.fingerprint == params[:fingerprint]

        targets = current.copies
        if params.key?(:copy)
          targets = targets.select { |copy| copy.public_id == params[:copy] }
          next :missing if targets.empty?
        end

        warnings = group_warnings(current).where(problematic_id: targets.map(&:id)).order(:id).lock.to_a
        changed = warnings.select { |warning| !warning.in_progress && warning.ignored != ignore }
        changed.each { |warning| authorize warning, :update? }
        changed.each { |warning| warning.update!(ignored: ignore) }

        review_targets = if native_only
          []
        elsif ignore
          warned_ids = warnings.map(&:problematic_id).to_set
          targets.reject { |copy| warned_ids.include?(copy.id) }
        else
          targets
        end
        [changed.length, review_targets.map(&:public_id)]
      end
      if outcome == :stale
        return render plain: "The indexed copies changed. Reload this comparison and review them again.", status: :conflict
      end
      return head :not_found if outcome == :missing

      changed, copy_ids = outcome
      @warning_copy = params[:copy]
      load_warning_counts
      unless native_only
        begin
          save_copy_acknowledgments(@digest, @snapshot, action, copy_ids, progress: @group_copy_progress)
        rescue ReviewStore::Error
          @copy_review_error = copy_acknowledgment_error
        end
        load_saved_review
      end
      if changed.positive? || copy_ids.empty?
        @warning_feedback = ignore ? "Acknowledged #{helpers.pluralize(changed, "duplicate warning")}." :
          "Reopened #{helpers.pluralize(changed, "duplicate warning")}."
      end
      render_comparison
    end

    def decision
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      return head :not_found unless load_group

      unless params[:fingerprint] == @snapshot.fingerprint
        return head :conflict
      end

      kind = params[:decision]
      return head :bad_request unless %w[prefer keep reviewed later clear].include?(kind)
      copy_id = params[:preferred].presence if %w[prefer reviewed].include?(kind)
      return head :bad_request if copy_id && @snapshot.copies.none? { |copy| copy.public_id == copy_id }
      if kind == "prefer" && !copy_id
        @review_feedback = "Choose a preferred copy first."
        return render_comparison
      end

      return keep_group_copies if kind == "keep"

      update_review(@digest, @snapshot) do |state|
        if %w[reviewed later].include?(kind)
          copy_id ||= state.dig("decision", "copy")
        end
        state["decision"] = (kind == "clear") ? nil : {"type" => kind, "copy" => copy_id}
      end
      load_saved_review
      if kind == "prefer" && params[:preview_links] == "1"
        prepare_group_plan
      elsif kind == "prefer"
        @keeper_updated = copy_id
      end
      render_comparison
    rescue ReviewStore::Error
      @review_feedback = "Manyfold could not save your review. Check the plugin’s review data folder."
      render_comparison
    end

    def import_reviews
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      raw = params[:reviews]
      return head :bad_request unless raw.is_a?(String) && raw.bytesize <= 256_000

      entries = JSON.parse(raw)
      return head :bad_request unless entries.is_a?(Array) && entries.size <= 50

      set_filters
      digests = entries.filter_map { |entry| checksum(entry["digest"]) if entry.is_a?(Hash) }.uniq
      snapshots = inventory.snapshots(digests)
      entries.each do |entry|
        next unless entry.is_a?(Hash)

        digest = checksum(entry["digest"])
        snapshot = snapshots[digest]
        next unless snapshot && snapshot.copies.size > 1 && [snapshot.fingerprint, snapshot.legacy_fingerprint].include?(entry["fingerprint"])

        ids = snapshot.copies.map(&:public_id)
        copied = Array(entry["copies"]) & ids
        decision = entry["decision"]
        update_review(digest, snapshot, import: true) do |state|
          state["copies"] = copied
          if decision.is_a?(Hash) && %w[prefer keep reviewed later].include?(decision["type"])
            state["decision"] = {"type" => decision["type"], "copy" => ids.include?(decision["copy"]) ? decision["copy"] : nil}
          end
        end
      end
      head :no_content
    rescue JSON::ParserError
      head :bad_request
    rescue ReviewStore::Error
      head :service_unavailable
    end

    def theme
      serve_asset("theme.css")
    end

    def script
      serve_asset("review.js")
    end

    def backups_script
      serve_asset("backups.js")
    end

    private

    def review_store
      @review_store ||= ReviewStore.new(
        ENV.fetch("DUPLICATE_ADJUDICATOR_REVIEW_ROOT") do
          File.join(ENV.fetch("PLUGINS_PATH", Rails.root.join("plugins").to_s), ".duplicate-adjudicator-reviews")
        end, current_user.id
      )
    end

    def saved_review(digest, snapshot)
      saved = review_store.read(digest)
      return saved if saved.nil? || saved["fingerprint"] == snapshot.fingerprint

      (saved["fingerprint"] == snapshot.legacy_fingerprint) ? saved.merge("fingerprint" => snapshot.fingerprint) : saved
    rescue ReviewStore::Error
      nil
    end

    def update_review(digest, snapshot, **options, &block)
      review_store.update(digest, snapshot.fingerprint, previous: snapshot.legacy_fingerprint, **options, &block)
    end

    def later_digests
      review_store.later
    rescue ReviewStore::Error
      []
    end

    # Groups with a saved outcome that need no warning update. The summary uses this as an estimate.
    def finished_reviews(rows)
      counts = rows.to_h { |row| [row.digest, row.count] }
      review_store.reviewed_digests.select do |digest|
        next unless counts.key?(digest)

        saved = review_store.read(digest)
        kind = saved&.dig("decision", "type")
        %w[keep reviewed].include?(kind) || (saved && kind != "later" && saved["copies"].size >= counts[digest])
      rescue ReviewStore::Error
        false
      end.to_set
    rescue ReviewStore::Error
      Set.new
    end

    def keep_group_copies
      outcome = acknowledge_page_group(@digest, @snapshot.fingerprint, keep: true)
      load_warning_counts
      load_saved_review
      @review_feedback = outcome[:error] || outcome[:notice] ||
        t("manydupes.kept_all", count: outcome[:acknowledged])
      render_comparison
    end

    def review_import_url
      mounted_url("/review-import")
    end

    def save_copy_acknowledgments(digest, snapshot, action, copy_ids, progress: nil, keep: false)
      added = 0
      update_review(digest, snapshot) do |state|
        if action == "acknowledge"
          added = (copy_ids - state["copies"]).size
          state["copies"] |= copy_ids
          saved_count = (progress[:unwarned] & state["copies"]).size
          if keep
            state["decision"] = {"type" => "keep", "copy" => state.dig("decision", "copy")}
          elsif state.dig("decision", "type") == "later" && saved_count + progress[:acknowledged] == snapshot.copies.size
            preferred = state.dig("decision", "copy")
            state["decision"] = preferred ? {"type" => "prefer", "copy" => preferred} : nil
          end
        else
          state["copies"] -= copy_ids
          if %w[keep reviewed].include?(state.dig("decision", "type"))
            preferred = state.dig("decision", "copy")
            state["decision"] = preferred ? {"type" => "prefer", "copy" => preferred} : nil
          end
        end
      end
      added
    end

    def copy_acknowledgment_error
      "ManyDupes could not save the copy acknowledgments. Check the plugin’s review data folder."
    end

    def acknowledge_linked_copies(copy_ids)
      unwarned = copy_ids & @group_copy_progress[:unwarned]
      return if unwarned.empty?

      save_copy_acknowledgments(@digest, @snapshot, "acknowledge", unwarned, progress: @group_copy_progress)
      load_saved_review
    rescue ReviewStore::Error
      @copy_review_error = copy_acknowledgment_error
    end

    def prepare_group_plan
      keeper = @records[@preferred_copy&.id]
      if keeper
        copies = @snapshot.copies.reject { |copy| copy.id == keeper.id }
        prepare_batch_plan(copies, keeper: keeper)
      else
        @storage_error = "Set a keeper on a copy’s card to review the group."
      end
    end

    def prepare_batch_plan(copies, keeper:)
      @restore_root = storage_operations.root
      @batch_keeper = @copy_by_id.fetch(keeper.id)
      records = inventory.records(copies, digest: @digest)
      @batch_preview = batch_preview_entries(copies, keeper: keeper, records: records)
      @link_complete = false
      refresh_link_completion if @batch_preview.all? { |entry| entry[:status] == :shared }
      fingerprints = batch_fingerprints(@batch_preview)
      return if fingerprints.empty?

      @batch_token = storage_verifier.generate({"context" => group_storage_context(@batch_keeper), "targets" => fingerprints},
        purpose: "link-copies", expires_in: 15.minutes)
    rescue StorageOperations::Error => error
      @storage_error = error.message
    end

    def batch_preview_entries(copies, keeper:, records:)
      planned_paths = Set.new
      copies.map do |copy|
        file = records[copy.id]
        next({copy: copy, status: :blocked, message: "This copy is no longer in the indexed group."}) unless file&.digest == keeper.digest

        pair = StoragePreview.call(keeper, file, folders: folders_checked)
        if pair.status == :same_file
          next({copy: copy, status: :shared, independent: pair.source_path != pair.target_path})
        end

        plan = storage_operations.plan(keeper, file, pair: pair)
        if !planned_paths.add?(pair.target_path)
          next({copy: copy, status: :alias_path, message: "Another record in this plan uses this same file path."})
        end
        {copy: copy, status: :eligible, plan: plan}
      rescue StorageOperations::Error => error
        {copy: copy, status: :blocked, message: error.message}
      end
    end

    def batch_fingerprints(entries)
      entries.filter_map do |entry|
        [entry.fetch(:copy).public_id, entry.fetch(:plan).batch_fingerprint] if entry[:plan]
      end.to_h
    end

    def acknowledge_zero_eligible_group(digest, group, snapshot, records)
      if !snapshot || snapshot.fingerprint != group.fetch("fingerprint")
        return {error: "The indexed copies changed. Review a new plan."}
      end

      keeper_copy = snapshot.copies.find { |copy| copy.public_id == group.fetch("keeper") }
      keeper = records[keeper_copy&.id]
      return {error: "The keeper is no longer available."} unless keeper&.digest == digest

      targets = snapshot.copies.reject { |copy| copy.id == keeper.id }
      if batch_preview_entries(targets, keeper: keeper, records: records).any? { |entry| entry[:plan] }
        return {error: "This group now has eligible copies. Review a new plan."}
      end

      acknowledge_page_group(digest, snapshot.fingerprint, warning_ids: group.fetch("warnings"), unwarned_ids: group.fetch("copies", []))
    end

    def acknowledge_page_group(digest, fingerprint, warning_ids: nil, unwarned_ids: nil, keep: false)
      snapshot, count = ::ModelFile.transaction do
        current = inventory.snapshot(digest, lock: true)
        next if current.copies.size < 2 || current.fingerprint != fingerprint

        scope = group_warnings(current).where(ignored: false, in_progress: false)
        scope = scope.where(id: warning_ids) if warning_ids
        warnings = scope.order(:id).lock.to_a
        warnings.each { |warning| authorize warning, :update? }
        warnings.each { |warning| warning.update!(ignored: true) }
        [current, warnings.size]
      end
      return {error: "The indexed copies changed. Reload the queue and review the group again."} unless snapshot

      progress = copy_progress(snapshot, warning_states(group_warnings(snapshot)))
      unwarned = progress[:unwarned]
      unwarned &= unwarned_ids if unwarned_ids
      copies_acknowledged, notice = save_page_copy_acknowledgments(digest, snapshot, progress, unwarned, keep: keep)
      {acknowledged: count, copies_acknowledged: copies_acknowledged, notice: notice, fingerprint: snapshot.fingerprint,
       linked: (queue_group_linked?(snapshot) unless keep), progress: progress, review: saved_review(digest, snapshot)}
    rescue ActiveRecord::ActiveRecordError, Pundit::NotAuthorizedError
      {error: "Manyfold could not acknowledge the warnings for this group."}
    end

    def save_page_copy_acknowledgments(digest, snapshot, progress, copies, keep:)
      return [0, nil] if copies.empty? && !keep

      [save_copy_acknowledgments(digest, snapshot, "acknowledge", copies, progress: progress, keep: keep), nil]
    rescue ReviewStore::Error
      [0, copy_acknowledgment_error]
    end

    def page_keeper(digest, snapshot, rule)
      copies = snapshot.copies
      case rule
      when "left", "right"
        review = saved_review(digest, snapshot)
        preferred = review.dig("decision", "copy") if review && review["fingerprint"] == snapshot.fingerprint
        left = copies.find { |copy| copy.public_id == preferred } || copies.first
        (rule == "left") ? left : copies.find { |copy| copy.id != left.id }
      when "folders"
        copies.min_by { |copy| [copy.indexed_path.count("/"), copy.indexed_path.length, copy.id] }
      when "alphabetical"
        copies.min_by { |copy| [copy.indexed_path.downcase, copy.id] }
      else
        copies.min_by { |copy| [copy.indexed_path.length, copy.id] }
      end
    end

    def save_page_keeper(keeper)
      update_review(@digest, @snapshot) do |state|
        state["decision"] = {"type" => "prefer", "copy" => keeper.public_id}
      end
    rescue ReviewStore::Error
      @review_feedback = "Manyfold could not save the keeper preference."
    end

    # Links copies until the time limit and returns those still to do. Every call finishes at least one.
    def apply_batch_plan(keeper, copies, fingerprints, acknowledge:)
      deadline = monotonic_time + link_seconds
      @batch_keeper = @copy_by_id.fetch(keeper.id)
      records = inventory.records(copies, digest: @digest)
      @batch_results = []
      storage_operations.index_together do
        copies.each do |copy|
          break if @batch_results.any? && monotonic_time >= deadline

          @batch_results << link_batch_member(keeper, copy, records[copy.id], fingerprints, acknowledge: acknowledge)
        end
      end
      load_warning_counts
      if acknowledge
        linked_ids = @batch_results.filter_map { |entry| entry.fetch(:copy).public_id if [:linked, :shared].include?(entry[:status]) }
        acknowledge_linked_copies([@batch_keeper.public_id, *linked_ids]) if linked_ids.any?
      end
      copies.drop(@batch_results.size)
    end

    def link_batch_member(keeper, copy, file, fingerprints, acknowledge:)
      return {copy: copy, status: :failed, message: "This copy is no longer in the indexed group."} unless file

      pair = StoragePreview.call(keeper, file)
      warning_ids = acknowledge ? planned_warning_ids([keeper.id, file.id]) : []
      if pair.status == :same_file
        return {copy: copy, status: :shared, independent: pair.source_path != pair.target_path,
                message: update_storage_warnings(warning_ids, ignored: true)}
      end

      id = storage_operations.apply_batch_member(keeper, file, digest: @digest,
        fingerprint: fingerprints.fetch(file.public_id), warnings: warning_ids)
      {copy: copy, status: :linked, id: id, independent: true, message: update_storage_warnings(warning_ids, ignored: true)}
    rescue StorageOperations::Error => error
      {copy: copy, status: error.linked ? :attention : :failed, id: error.backup_id, message: error.message}
    end

    # A long plan is linked over several requests. Each passes its signed results to the next one.
    def link_results_token
      results = @batch_results.map do |entry|
        [entry.fetch(:copy).public_id, *entry.values_at(:status, :id, :independent, :message)]
      end
      storage_verifier.generate({"plan" => params[:plan], "results" => results}, purpose: "link-results", expires_in: 15.minutes)
    end

    def earlier_link_results
      saved = storage_verifier.verified(params[:results].to_s, purpose: "link-results")
      return [] unless saved && saved["plan"] == params[:plan]

      copies = @snapshot.copies.index_by(&:public_id)
      saved.fetch("results").map do |public_id, status, id, independent, message|
        {copy: copies.fetch(public_id), status: status.to_sym, id: id, independent: independent, message: message}
      end
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def group_storage_context(keeper)
      [current_user.id.to_s, @digest, keeper.public_id, @snapshot.fingerprint] if keeper
    end

    def storage_context
      [current_user.id.to_s, @digest, @left.public_id, @right.public_id, @snapshot.fingerprint]
    end

    def storage_verifier
      Rails.application.message_verifier("duplicate-adjudicator-storage")
    end

    def storage_operations
      @storage_operations ||= StorageOperations.new(@libraries)
    end

    def planned_warning_ids(ids)
      problems = group_warnings.where(problematic_id: ids, ignored: false, in_progress: false).to_a
      problems.each { |problem| authorize problem, :update? }
      problems.map(&:id)
    end

    def update_storage_warnings(ids, ignored:)
      return if ids.blank?

      ::Problem.transaction do
        problems = policy_scope(::Problem.including_ignored).where(id: ids, category: :duplicate,
          problematic_type: "ModelFile", ignored: !ignored, in_progress: false).order(:id).lock.to_a
        problems.each { |problem| authorize problem, :update? }
        problems.each { |problem| problem.update!(ignored: ignored) }
      end
      nil
    rescue ActiveRecord::ActiveRecordError, Pundit::NotAuthorizedError
      "The disk operation finished. Update its warnings on the Manyfold Problems screen."
    end

    def load_backups
      @title = t("manydupes.backups.title")
      @backup_view = BACKUP_VIEWS.key?(params[:view]) ? params[:view] : "pending"
      @backup_age = params[:age].to_i if BACKUP_AGES.include?(params[:age].to_s.to_i)
      @backup_counts = BACKUP_VIEWS.transform_values { 0 }
      @batches = []
      @libraries = policy_scope(::Library).to_a
      @restore_root = storage_operations.root
      batches = storage_operations.batches
      # Records from links that finished but were not marked linked. Earlier versions left these
      # behind, and the share's device number may have changed since.
      unfinished = batches.select { |batch| batch["state"] == "pending" }
      if unfinished.any? && !::SiteSettings.demo_mode_enabled? && storage_operations.settle(unfinished).any?
        batches = storage_operations.batches
      end
      @pending_bytes = storage_operations.pending_bytes(batches)
      views = BACKUP_VIEWS.flat_map { |view, states| states.map { |state| [state, view] } }.to_h
      by_view = batches.group_by { |batch| views.fetch(batch.fetch("state")) }
      by_view.each { |view, items| @backup_counts[view] = items.size }

      # A link to one record opens the view and page that contain it.
      saved = batches.index_by { |batch| batch.fetch("id") }
      record = params[:record] if params[:record].is_a?(String) && saved.key?(params[:record])
      if record
        @backup_view = views.fetch(saved.fetch(record).fetch("state"))
        @backup_age = nil
      end
      matching = by_view.fetch(@backup_view, [])
      if @backup_age
        cutoff = @backup_age.days.ago.utc.iso8601
        matching = matching.select { |batch| batch.fetch("created_at") < cutoff }
      end
      @backup_total = matching.size
      @backup_pages = [(matching.size.to_f / BACKUPS_PER_PAGE).ceil, 1].max
      page = record ? matching.index { |batch| batch["id"] == record } / BACKUPS_PER_PAGE + 1 : params[:page].to_s.to_i
      @backup_page = page.clamp(1, @backup_pages)
      @batches = matching.slice((@backup_page - 1) * BACKUPS_PER_PAGE, BACKUPS_PER_PAGE) || []
      @backup_states = @batches.to_h { |batch| [batch.fetch("id"), storage_operations.state(batch)] }
      load_attention_report(matching) if @backup_view == "attention"
      # Waiting originals can be purged. Records that stopped before saving an original can be cleared.
      @bulk_action = {"pending" => "purge", "attention" => "clear"}[@backup_view]
      @purge_choices = @bulk_action ? matching.map { |batch| [batch.fetch("id"), batch["allocation_bytes"].to_i] } : []
    rescue StorageOperations::Error => error
      @backup_error = error.message
    end

    # Group the records in Needs attention by what is on disk, so people can see why they need review.
    def load_attention_report(records)
      @record_facts = {}
      @attention_report = Hash.new(0)
      @attention_checked = 0
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + attention_report_seconds
      records.each do |batch|
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        facts = storage_operations.inspect_record(batch)
        @record_facts[batch.fetch("id")] = facts
        @attention_report[facts.values_at("library", "saved", "same_file", "same_size")] += 1
        @attention_checked += 1
      end
    rescue StorageOperations::Error, SystemCallError
      @attention_report = nil
    end

    def backup_time(batch)
      Time.iso8601(batch.fetch("created_at")).in_time_zone.strftime("%Y-%m-%d %H:%M %Z")
    rescue ArgumentError
      batch.fetch("created_at")
    end

    def reclaimable_bytes(batch)
      storage_operations.reclaimable_bytes(batch)
    end

    def finish_backup(action)
      authorize ::Library, :index?
      return head :forbidden if ::SiteSettings.demo_mode_enabled?
      formats = (action == :restore) ? [:html] : [:html, :json]
      return head :not_acceptable unless formats.include?(request.format.symbol)
      return head :bad_request unless params[:confirm] == "1"

      @libraries = policy_scope(::Library).to_a
      batch = storage_operations.read(params[:id])
      return head :not_found unless batch

      if action == :clear
        storage_operations.clear(batch.fetch("id"))
        return render json: {bytes: 0} if request.format.json?

        flash[:notice] = "Cleared the record."
        return redirect_to backups_url(view: params[:view].presence, age: params[:age].presence, page: params[:page].presence), status: :see_other
      end

      file = policy_scope(::ModelFile).where(model_id: policy_scope(::Model).local
        .where(library_id: @libraries.map(&:id)).reorder(nil).select(:id))
        .find_by(public_id: batch.fetch("target_file"))
      already_finished = storage_operations.state(batch) == ((action == :restore) ? "restored" : "purged")
      bytes = reclaimable_bytes(batch)
      result = storage_operations.finish(params[:id], file, action)
      return render json: {bytes: bytes} if request.format.json?

      if action == :restore && !already_finished
        warning_error = update_storage_warnings(result["warnings"], ignored: false)
        review_error = reopen_restored_copy(result.fetch("digest"), result.fetch("target_file"))
        flash[:alert] = [warning_error, review_error].compact.join(" ").presence
      end
      flash[:notice] = (action == :restore) ? "Restored the original file." : "Purged the saved original."
      redirect_to backups_url(view: params[:view].presence, age: params[:age].presence, page: params[:page].presence), status: :see_other
    rescue StorageOperations::Error => error
      return render json: {error: error.message}, status: :unprocessable_content if request.format.json?

      load_backups
      @backup_error = error.message
      render :backups, status: :unprocessable_content
    end

    def reopen_restored_copy(digest, public_id)
      snapshot = inventory.snapshot(digest)
      saved = saved_review(digest, snapshot)
      return unless saved && saved["fingerprint"] == snapshot.fingerprint && saved.fetch("copies").include?(public_id)

      save_copy_acknowledgments(digest, snapshot, "reopen", [public_id])
      nil
    rescue ReviewStore::Error
      "The original was restored. ManyDupes could not reopen its copy acknowledgment."
    end

    # Pass record to open the page that lists one saved original.
    def backups_url(record: nil, **options)
      path = mounted_url("/backups", record: record, **options)
      record ? "#{path}#backup-#{record}" : path
    end

    def backup_action_url(id, action)
      mounted_url("/backups/#{id}/#{action}")
    end

    def is_api_request?
      false
    end

    def require_html
      head :not_acceptable unless request.format.html?
    end

    def private_response
      response.headers["Cache-Control"] = "private, no-store"
      response.headers["X-Content-Type-Options"] = "nosniff"
      @indexing_directives = "noindex, noai, noimageai"
      response.headers["X-Robots-Tag"] = @indexing_directives
    end

    def serve_asset(name)
      authorize ::Library, :index?
      asset = ASSETS.fetch(name)
      # The version in the URL changes with the content, so browsers can keep each one.
      response.headers["Cache-Control"] = "private, max-age=31536000, immutable" if params[:v] == asset[:version]
      response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
      render plain: asset[:body], content_type: asset[:mime]
    end

    def set_filters
      @libraries = policy_scope(::Library).to_a
      @library = @libraries.find { |record| record.public_id == params[:library] } if params[:library].is_a?(String)
      @folder = params[:folder].presence if params[:folder].is_a?(String)
      @search = params[:q].is_a?(String) ? params[:q].strip[0, 160] : ""
      @type = params[:type] if Index::FILE_TYPES.key?(params[:type])
      @sort = (params[:sort] == "checksum") ? "checksum" : "savings"
      @after = queue_cursor(params[:after])
      @review_view = (params[:review] == "all") ? "all" : nil
      @page_size = page_size(params[:per_page]) || page_size(cookies[PAGE_SIZE_COOKIE]) || Index::GROUPS_PER_PAGE
    end

    def page_size(value)
      Index::PAGE_SIZES.find { |size| size.to_s == value }
    end

    # Each browser keeps its own page size, so links do not need to carry it.
    def remember_page_size
      return unless page_size(params[:per_page])

      cookies[PAGE_SIZE_COOKIE] = {value: @page_size.to_s, expires: 1.year, path: request.script_name.presence || "/",
        httponly: true, same_site: :lax}
    end

    def queue_filters
      {library_id: @library&.id, folder: @folder, search: @search, type: @type}
    end

    def visible_models
      policy_scope(::Model).local.where(library_id: @libraries.map(&:id)).reorder(nil)
    end

    def inventory
      @inventory ||= Index.new(policy_scope(::ModelFile).joins(:model).where(model_id: visible_models.select(:id)))
    end

    def load_group
      @digest = checksum(params[:digest])
      return false unless @digest

      set_filters
      @snapshot = inventory.snapshot(@digest)
      return false if @snapshot.copies.size < 2

      @title = "Compare duplicate files"
      @total_pages = (@snapshot.copies.size + Index::COPIES_PER_PAGE - 1) / Index::COPIES_PER_PAGE
      raw_page = params[:copies].to_s
      @page = raw_page.match?(/\A[0-9]{1,9}\z/) ? raw_page.to_i.clamp(1, @total_pages) : 1
      copies = @snapshot.copies.slice((@page - 1) * Index::COPIES_PER_PAGE, Index::COPIES_PER_PAGE)
      @copy_by_id = @snapshot.copies.index_by(&:id)
      load_saved_review
      selected_ids = [params[:left], params[:right], @preferred_copy&.public_id]
      selected = @snapshot.copies.select { |copy| selected_ids.include?(copy.public_id) }
      @records = inventory.records((copies + selected).uniq, digest: @digest)
      @copies = copies.select { |copy| @records.key?(copy.id) }
      return false if @copies.empty?

      @left = file_choice(params[:left]) || @records[@preferred_copy&.id] || @records.fetch(@copies.first.id)
      @right = file_choice(params[:right], excluding: @left.id) ||
        @copies.filter_map { |copy| @records[copy.id] }.find { |file| file.id != @left.id }
      # Keep both cards available when the last page has just one copy.
      if @right.nil?
        other = @snapshot.copies.find { |copy| copy.id != @left.id }
        @records.merge!(inventory.records([other], digest: @digest))
        @right = @records[other.id]
      end
      return false unless @right

      @listed_copies = [@preferred_copy, *@copies].compact.uniq.select { |copy| @records.key?(copy.id) }
      previews = @listed_copies.map { |copy| @records.fetch(copy.id) }
      @preview_file = previews.find(&:has_render?) || previews.first
      models = @records.values.map(&:model).uniq
      @model_file_counts = inventory.model_file_counts(models.map(&:id))
      collection_ids = models.flat_map { |model| model.collections.map(&:id) }.uniq
      visible_collections = policy_scope(::Collection).where(id: collection_ids).index_by(&:id)
      @collections_by_model = models.to_h do |model|
        [model.id, model.collections.filter_map { |collection| visible_collections[collection.id] }]
      end
      load_warning_counts
      unless inline?
        sizes = @snapshot.copies.map(&:size)
        cursor = (@sort == "savings") ? "#{sizes.sum - sizes.max}-#{@digest}" : @digest
        @next_group = if @review_view.nil?
          pending_rows(after: cursor, size: 1, check_links: true, seconds: first_scan_seconds).first.first
        else
          inventory.rows(**queue_filters, after: cursor, sort: @sort, limit: 1).first
        end
      end
      true
    end

    def duplicate_warnings
      policy_scope(::Problem.including_ignored).where(category: :duplicate, problematic_type: "ModelFile")
    end

    def group_warnings(snapshot = @snapshot)
      duplicate_warnings.where(problematic_id: snapshot.copies.map(&:id))
    end

    def acknowledged_warnings
      duplicate_warnings.where(ignored: true).reorder(nil).select(:problematic_id)
    end

    def load_pending_groups(after:, size:, check_links:, seconds:)
      rows, @next_page = pending_rows(after: after, size: size, check_links: check_links, seconds: seconds)
      @groups = inventory.load_examples(rows)
    end

    # Walks the queue past finished groups. Returns up to size rows, and the cursor for the next request
    # when more groups remain or the time limit was reached.
    def pending_rows(after:, size:, check_links:, seconds:)
      deadline = monotonic_time + seconds
      later = later_digests
      found = []
      cursor = after
      limit = SCAN_ROWS
      loop do
        rows = inventory.rows(**queue_filters, after: cursor, sort: @sort, limit: limit,
          acknowledged: acknowledged_warnings, always: later)
        rows.each_slice((limit > SCAN_ROWS) ? SCAN_SLICE * 10 : SCAN_SLICE) do |slice|
          load_queue_states(slice)
          slice.each do |row|
            next unless needs_review?(row.digest, check_links: check_links)
            return [found, found.last.cursor(@sort)] if found.size == size

            found << row
          end
          cursor = slice.last.cursor(@sort)
          return [found, cursor] if monotonic_time >= deadline && (rows.size == limit || slice.last != rows.last)
        end
        return [found, nil] if rows.size < limit

        # Every query groups all matching files again, whatever its limit. Ask for the rest at once
        # when many finished groups come first.
        limit = MAX_SCAN_ROWS
      end
    end

    # Matches updateQueueRow in review.js, which applies the same rules after each action.
    def needs_review?(digest, check_links:)
      snapshot = @queue_snapshots[digest]
      return false unless snapshot

      progress = @queue_copy_progress.fetch(digest)
      return true if progress[:open].positive? || progress[:in_progress].positive?

      saved = @queue_saved_reviews[digest]
      saved = nil unless saved && saved["fingerprint"] == snapshot.fingerprint
      kind = saved&.dig("decision", "type")
      return true if kind == "later"
      return false if %w[keep reviewed].include?(kind)

      acknowledged = progress[:acknowledged] + (saved ? (progress[:unwarned] & saved["copies"]).size : 0)
      acknowledged < progress[:total] && !(check_links && queue_group_linked?(snapshot))
    end

    def load_queue_states(groups)
      snapshots = inventory.snapshots(groups.map(&:digest))
      states = warning_states(duplicate_warnings.where(problematic_id: snapshots.values.flat_map { |snapshot| snapshot.copies.map(&:id) }))
      (@queue_snapshots ||= {}).merge!(snapshots)
      (@queue_saved_reviews ||= {}).merge!(snapshots.to_h { |digest, snapshot| [digest, saved_review(digest, snapshot)] })
      (@queue_copy_progress ||= {}).merge!(snapshots.transform_values { |snapshot| copy_progress(snapshot, states) })
    end

    def queue_label(digest)
      progress = @queue_copy_progress[digest]
      "Warnings acknowledged" if progress && progress[:acknowledged].positive? && progress[:acknowledged] == progress[:total]
    end

    def warning_states(scope)
      scope.pluck(:problematic_id, :ignored, :in_progress).to_h do |id, ignored, in_progress|
        state = if ignored
          "acknowledged"
        elsif in_progress
          "in_progress"
        else
          "open"
        end
        [id, state]
      end
    end

    def copy_progress(snapshot, states)
      counts = snapshot.copies.map { |copy| states[copy.id] }.tally
      {
        total: snapshot.copies.size,
        acknowledged: counts.fetch("acknowledged", 0),
        open: counts.fetch("open", 0),
        in_progress: counts.fetch("in_progress", 0),
        unwarned: snapshot.copies.reject { |copy| states.key?(copy.id) }.map(&:public_id)
      }
    end

    def queue_group_linked?(snapshot)
      snapshot.path_counts.size > 1 && StoragePreview.all_linked?(snapshot.copies, libraries_by_id, distinct_paths: true, folders: folders_checked)
    end

    # For showing plans and the queue. Actions that change files check every folder again.
    def folders_checked
      @folders_checked ||= StoragePreview::Folders.new
    end

    def libraries_by_id
      @libraries_by_id ||= @libraries.index_by(&:id)
    end

    def load_warning_counts
      @warning_states = warning_states(group_warnings)
      @group_copy_progress = copy_progress(@snapshot, @warning_states)
      @ignored_warnings = @group_copy_progress[:acknowledged]
    end

    def inline?
      params[:inline] == "1"
    end

    def load_saved_review
      @saved_review = saved_review(@digest, @snapshot)
      @preferred_copy = nil
      if @saved_review && @saved_review["fingerprint"] == @snapshot.fingerprint
        preferred = @saved_review.dig("decision", "copy")
        @preferred_copy = @snapshot.copies.find { |copy| copy.public_id == preferred } if preferred
      end
    end

    def refresh_link_completion
      @link_complete = StoragePreview.all_linked?(@snapshot.copies, libraries_by_id)
    end

    def render_comparison
      @group_review_label = if @link_complete
        "All copies linked"
      elsif @ignored_warnings == @snapshot.copies.size
        "Warnings acknowledged"
      end

      if inline?
        render partial: "comparison", layout: false
      else
        render :show
      end
    end

    def file_choice(public_id, excluding: nil)
      @records.values.find { |file| file.public_id == public_id && file.id != excluding }
    end

    def checksum(value)
      value if value.is_a?(String) && Index::SHA512.match?(value)
    end

    def queue_cursor(value)
      return checksum(value) unless @sort == "savings"

      value if value.is_a?(String) && /\A[0-9]{1,24}-[0-9a-f]{128}\z/.match?(value)
    end

    def filter_params
      {library: @library&.public_id, folder: @folder, q: @search.presence, type: @type, after: @after, review: @review_view,
       sort: (@sort unless @sort == "savings")}
    end

    def queue_url(**options)
      mounted_url("/", **filter_params.merge(options))
    end

    def folders_url
      mounted_url("/folders")
    end

    def summary_url
      mounted_url("/summary", **filter_params.merge(after: nil))
    end

    def page_link_url(action)
      mounted_url("/page-links/#{action}", **filter_params)
    end

    def queue_links_url
      mounted_url("/queue-links")
    end

    def group_url(digest = @digest, **options)
      mounted_url("/group/#{digest}", **filter_params.merge(options))
    end

    def verify_url
      group_action_url("verify")
    end

    def group_action_url(action, **options)
      mounted_url("/group/#{@digest}/#{action}", **filter_params.merge(copies: @page,
        left: @left.public_id, right: @right.public_id).merge(options))
    end

    def copy_label(copy)
      "#{libraries_by_id.fetch(copy.library_id).name} / #{copy.indexed_path}"
    end

    def asset_url(name)
      mounted_url("/#{name}", v: ASSETS.fetch(name).fetch(:version))
    end

    def mounted_url(path, **query)
      prefix = request.script_name.to_s.chomp("/")
      encoded = query.compact.to_query
      encoded.empty? ? prefix + path : "#{prefix}#{path}?#{encoded}"
    end

    def core_routes
      Rails.application.routes.url_helpers
    end

    def native_duplicate_warnings_url
      core_routes.problems_path(category: ["duplicate"])
    end

    def native_warning_status(progress)
      if progress[:open].positive?
        "#{helpers.pluralize(progress[:open], "Manyfold warning")} open"
      elsif progress[:in_progress].positive?
        "Manyfold check in progress"
      end
    end

    def native_file_url(file, **options)
      core_routes.model_model_file_path(file.model, file, **options)
    end

    # Avoid loading full-size photos when Manyfold has no smaller version of an image.
    def thumbnail_url(file)
      derivatives = file.attachment_attacher.derivatives
      if file.has_render?
        native_file_url(file, derivative: "render", format: derivatives[:render].extension.presence || "png")
      elsif file.is_image? && (derivatives.key?(:preview) || file.size.to_i < 1.megabyte)
        native_file_url(file, derivative: "preview", format: file.extension)
      end
    end

    def roles_for(copy, file)
      roles = []
      roles << "Model preview" if copy.preview
      roles << "Entrypoint" if copy.entrypoint
      if file.is_3d_model? || file.is_slicer_file?
        roles << "Presupported" if copy.support == true
        roles << "Unsupported" if copy.support == false
      end
      roles << "Shared path" if @snapshot.shared_path?(copy)
      roles
    end

    def review_namespace
      key = Rails.application.key_generator.generate_key("duplicate-adjudicator/reviews", 32)
      OpenSSL::HMAC.hexdigest("SHA256", key, "#{request.script_name}\0#{current_user.id}")
    end
  end
end
