# frozen_string_literal: true

module DuplicateAdjudicator
  # Links the groups of a page plan in the background, with the same checks as linking from a comparison.
  class PageLinker
    include Pundit::Authorization
    include Linking

    # Files of this many groups are read and hashed side by side.
    GROUPS_AHEAD = 12

    attr_reader :current_user

    def initialize(user, run)
      @current_user = user
      @run = run
      @libraries = policy_scope(::Library).to_a
      storage_operations.lock_seconds = 60
    end

    def link(groups)
      groups.each_slice(GROUPS_AHEAD) do |slice|
        break if @run.stopping?

        storage_operations.verify_ahead(files_of(slice)) do
          storage_operations.index_together { link_slice(slice) }
        end
      end
    end

    private

    def link_slice(groups)
      groups.each do |group|
        break if @run.stopping?

        outcome = link_group(group)
        @run.add(group.fetch("digest"), group.fetch("targets").size, outcome)
      end
    end

    def files_of(groups)
      snapshots = inventory.snapshots(groups.map { |group| group.fetch("digest") })
      copies = groups.flat_map do |group|
        wanted = [group.fetch("keeper"), *group.fetch("targets").keys].to_set
        snapshots[group.fetch("digest")]&.copies.to_a.select { |copy| wanted.include?(copy.public_id) }
      end
      records = inventory.records(copies, digest: snapshots.keys)
      copies.filter_map { |copy| records[copy.id] }
    end

    def link_group(group)
      @digest = group.fetch("digest")
      @review_feedback = @copy_review_error = nil
      fingerprints = group.fetch("targets")
      @snapshot = inventory.snapshot(@digest)
      keeper_copy = @snapshot.copies.find { |copy| copy.public_id == group.fetch("keeper") }
      unless keeper_copy && @snapshot.fingerprint == group.fetch("fingerprint")
        return {"results" => [], "error" => "The indexed copies changed. Review a new plan for this group."}
      end

      keeper = inventory.records([keeper_copy], digest: @digest)[keeper_copy.id]
      return {"results" => [], "error" => "The keeper is no longer available."} unless keeper

      @copy_by_id = @snapshot.copies.index_by(&:id)
      targets = @snapshot.copies.select { |copy| fingerprints.key?(copy.public_id) }
      apply_batch_plan(keeper, targets, fingerprints, acknowledge: @run.plan["acknowledge"])
      refresh_link_completion
      if @batch_results.any? { |entry| [:linked, :shared, :attention].include?(entry[:status]) }
        save_page_keeper(keeper_copy)
      end
      results = @batch_results.map do |entry|
        {"copy" => copy_label(entry.fetch(:copy)), "status" => entry.fetch(:status).to_s, "message" => entry[:message], "id" => entry[:id]}
      end
      {"results" => results, "fingerprint" => @snapshot.fingerprint, "linked" => @link_complete, "progress" => @group_copy_progress,
       "review" => saved_review(@digest, @snapshot), "notice" => [@review_feedback, @copy_review_error].compact.join(" ").presence}
    rescue ActiveRecord::ActiveRecordError, Pundit::NotAuthorizedError, SystemCallError => error
      Rails.logger.warn("ManyDupes could not link a group (#{error.class})")
      {"results" => [], "error" => "Manyfold could not finish this group. Review a new plan for it."}
    end

    # There is no request to keep short here. Stop between copies if asked to.
    def link_seconds = 0

    def link_time_over?(_deadline) = @run.stopping?

    def copy_finished = @run.copy_finished
  end
end
