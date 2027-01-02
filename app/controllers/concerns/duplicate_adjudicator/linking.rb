# frozen_string_literal: true

module DuplicateAdjudicator
  # What the pages and the background job share: reading groups, saving reviews, and linking copies.
  # Needs Pundit, current_user, link_seconds, and @libraries.
  module Linking
    private

    def review_store
      @review_store ||= ReviewStore.default(current_user.id)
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
      storage_operations.verify_ahead([keeper, *records.values_at(*copies.map(&:id)).compact]) do
        storage_operations.index_together do
          copies.each do |copy|
            break if @batch_results.any? && link_time_over?(deadline)

            @batch_results << link_batch_member(keeper, copy, records[copy.id], fingerprints, acknowledge: acknowledge)
            copy_finished
          end
        end
      end
      load_warning_counts
      if acknowledge
        linked_ids = @batch_results.filter_map { |entry| entry.fetch(:copy).public_id if [:linked, :shared].include?(entry[:status]) }
        acknowledge_linked_copies([@batch_keeper.public_id, *linked_ids]) if linked_ids.any?
      end
      copies.drop(@batch_results.size)
    end

    def link_time_over?(deadline)
      monotonic_time >= deadline
    end

    # The background job counts copies here.
    def copy_finished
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

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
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

    def visible_models
      policy_scope(::Model).local.where(library_id: @libraries.map(&:id)).reorder(nil)
    end

    # The library file that a saved original belongs to.
    def backup_file(batch)
      policy_scope(::ModelFile).where(model_id: visible_models.select(:id)).find_by(public_id: batch.fetch("target_file"))
    end

    def inventory
      @inventory ||= Index.new(policy_scope(::ModelFile).joins(:model).where(model_id: visible_models.select(:id)))
    end

    def duplicate_warnings
      policy_scope(::Problem.including_ignored).where(category: :duplicate, problematic_type: "ModelFile")
    end

    def group_warnings(snapshot = @snapshot)
      duplicate_warnings.where(problematic_id: snapshot.copies.map(&:id))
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

    def libraries_by_id
      @libraries_by_id ||= @libraries.index_by(&:id)
    end

    def load_warning_counts
      @warning_states = warning_states(group_warnings)
      @group_copy_progress = copy_progress(@snapshot, @warning_states)
      @ignored_warnings = @group_copy_progress[:acknowledged]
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

    def copy_label(copy)
      "#{libraries_by_id.fetch(copy.library_id).name} / #{copy.indexed_path}"
    end
  end
end
