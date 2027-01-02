# frozen_string_literal: true

require "duplicate_adjudicator/version"
require "duplicate_adjudicator/index"
require "duplicate_adjudicator/verification"
require "duplicate_adjudicator/review_store"
require "duplicate_adjudicator/side_by_side"
require "duplicate_adjudicator/storage_preview"
require "duplicate_adjudicator/storage_operations"
require "duplicate_adjudicator/thumbnail"
require "duplicate_adjudicator/link_run"
require "duplicate_adjudicator/purge_run"

module DuplicateAdjudicator
  class Engine < ::Rails::Engine
  end
end
