# frozen_string_literal: true

module DuplicateAdjudicator
  # Runs the block for several items at once and returns the results in order. Looking up files on a network
  # share is mostly waiting. Blocks must not use the database.
  module SideBySide
    THREADS = 8

    def self.map(items)
      return items.map { |item| yield item } if items.size < 2

      waiting = Queue.new
      items.each_with_index { |item, index| waiting << [item, index] }
      waiting.close
      results = Array.new(items.size)
      workers = Array.new([THREADS, items.size].min) do
        Thread.new do
          while (item, index = waiting.pop)
            results[index] = yield(item)
          end
        end.tap { |thread| thread.report_on_exception = false }
      end
      workers.each(&:join)
      results
    ensure
      waiting&.clear
      workers&.each { |thread| thread.join rescue nil } # standard:disable Style/RescueModifier
    end
  end
end
