# frozen_string_literal: true

require "digest"
require "json"
require "pathname"

module DuplicateAdjudicator
  class Index
    GROUPS_PER_PAGE = 24
    PAGE_SIZES = [24, 50, 100, 250, 500, 1000].freeze
    # Most groups one request may check or change. The browser splits larger pages into several requests.
    GROUPS_PER_REQUEST = 24
    COPIES_PER_PAGE = 50
    SHA512 = /\A[0-9a-f]{128}\z/

    SAVINGS = "SUM(model_files.size) - MAX(model_files.size)"

    # Manyfold media categories for each file type filter. "other" covers every remaining extension.
    FILE_TYPES = {
      "models" => [:model, :slicer],
      "images" => [:image],
      "documents" => [:document],
      "archives" => [:archive],
      "other" => nil
    }.freeze

    Group = Struct.new(:digest, :count, :model_count, :savings, :example_id, :example) do
      def cursor(sort)
        (sort == "savings") ? "#{savings}-#{digest}" : digest
      end
    end
    Copy = Struct.new(:id, :public_id, :model_id, :library_id, :path, :filename, :preview, :entrypoint, :support,
      :size, :name) do
      def indexed_path
        Pathname.new(File.join(path, filename)).cleanpath.to_s
      end

      def storage_key
        [library_id, indexed_path]
      end
    end

    Snapshot = Struct.new(:copies, :path_counts, :fingerprint) do
      # Releases before 0.14.0 also reset reviews when a model was renamed or its preview or support flags changed.
      def legacy_fingerprint
        @legacy_fingerprint ||= Digest::SHA256.hexdigest(JSON.generate(copies.map(&:to_a)))
      end

      def shared_path?(copy)
        path_counts.fetch(copy.storage_key) > 1
      end
    end

    # Top-level folders, plus the parents and immediate subfolders of the current folder.
    def self.folder_choices(paths, current = nil)
      parts = current.to_s.split("/")
      choices = (1..parts.size).map { |depth| parts.first(depth).join("/") }.to_set
      paths.each do |path|
        next if path.to_s.empty? || path == "."

        folders = path.split("/")
        choices << folders.first
        choices << folders.first(parts.size + 1).join("/") if parts.any? && folders.first(parts.size) == parts
      end
      choices.sort_by { |path| [path.downcase, path] }
    end

    def initialize(files)
      @files = files.reorder(nil)
      @candidates = @files.without_special.where("model_files.size > 0").where.not(digest: [nil, ""])
    end

    # One Group per duplicated checksum, without its example file.
    # Pass acknowledged to leave out groups whose copies all have an acknowledged warning, except those in always.
    def rows(after: nil, sort: "savings", limit: nil, acknowledged: nil, always: [], **filters)
      grouped = matching(**filters).group("model_files.digest").having("COUNT(*) > 1")
      if acknowledged
        remaining = "COUNT(*) > SUM(CASE WHEN model_files.id IN (#{acknowledged.to_sql}) THEN 1 ELSE 0 END)"
        grouped = always.any? ? grouped.having("(#{remaining}) OR model_files.digest IN (:always)", always: always) : grouped.having(remaining)
      end
      if sort == "savings"
        if after
          bytes, digest = after.split("-", 2)
          grouped = grouped.having("(#{SAVINGS}) < :size OR ((#{SAVINGS}) = :size AND model_files.digest > :digest)",
            size: bytes.to_i, digest: digest)
        end
        grouped = grouped.order(Arel.sql("(#{SAVINGS}) DESC"), "model_files.digest")
      else
        grouped = grouped.where("model_files.digest > ?", after) if after
        grouped = grouped.order("model_files.digest")
      end
      fields = ["COUNT(*)", "COUNT(DISTINCT model_files.model_id)", SAVINGS, "MIN(model_files.id)"].map { |sql| Arel.sql(sql) }
      grouped.limit(limit).pluck(:digest, *fields).map do |digest, count, model_count, savings, example_id|
        Group.new(digest: digest, count: count, model_count: model_count, savings: savings.to_i, example_id: example_id)
      end
    end

    def load_examples(groups)
      examples = @files.where(id: groups.map(&:example_id)).preload(model: :library).index_by(&:id)
      groups.each { |group| group.example = examples[group.example_id] }.select(&:example)
    end

    def snapshot(digest, lock: false)
      snapshots([digest], lock: lock).fetch(digest) { build_snapshot([]) }
    end

    def snapshots(digests, lock: false)
      return {} if digests.empty?

      group = @candidates.where(digest: digests).order("model_files.id")
      group = group.lock if lock
      rows = group.pluck("model_files.digest", "model_files.id", "model_files.public_id", "model_files.model_id",
        "models.library_id", "models.path", "model_files.filename", "models.preview_file_id", "models.entrypoint_id",
        "model_files.presupported", "model_files.size", "models.name")
      rows.group_by(&:first).transform_values do |group_rows|
        copies = group_rows.map do |_digest, id, public_id, model_id, library_id, path, filename, preview_id, entrypoint_id, support, size, name|
          Copy.new(id: id, public_id: public_id, model_id: model_id, library_id: library_id, path: path, filename: filename,
            preview: preview_id == id, entrypoint: entrypoint_id == id, support: support, size: size, name: name)
        end
        build_snapshot(copies)
      end
    end

    def records(copies, digest:)
      @candidates.where(id: copies.map(&:id), digest: digest).preload(model: [:library, :collections]).index_by(&:id)
    end

    def file(public_id)
      @files.preload(model: :library).find_by(public_id: public_id)
    end

    def model_file_counts(model_ids)
      @files.without_special.where(model_id: model_ids).group("model_files.model_id").count
    end

    private

    def build_snapshot(copies)
      Snapshot.new(copies: copies, path_counts: copies.map(&:storage_key).tally,
        fingerprint: Digest::SHA256.hexdigest(JSON.generate(copies.map do |copy|
          [copy.id, copy.public_id, copy.library_id, copy.path, copy.filename, copy.size]
        end)))
    end

    # Every candidate in the checksum groups where at least one copy matches the filters.
    def matching(library_id: nil, folder: nil, search: nil, type: nil)
      return @candidates unless library_id || folder || search.present? || type

      seeds = @candidates
      seeds = seeds.where(models: {library_id: library_id}) if library_id
      if folder
        seeds = in_folder(seeds, folder)
      end
      if search.present?
        literal = ::ModelFile.sanitize_sql_like(search.downcase, "!")
        seeds = seeds.where(
          "LOWER(model_files.filename) LIKE :search ESCAPE '!' OR LOWER(models.path) LIKE :search ESCAPE '!' OR LOWER(models.name) LIKE :search ESCAPE '!'",
          search: "%#{literal}%"
        )
      end
      seeds = with_type(seeds, type) if type
      @candidates.where(digest: seeds.select(:digest))
    end

    # PostgreSQL can estimate how many paths match LIKE, but not SUBSTR. Without that estimate it picks a plan
    # that takes several times longer for a large folder. LIKE ignores case in other databases.
    def in_folder(files, folder)
      prefix = "#{folder}/"
      if ::ModelFile.connection_db_config.adapter.start_with?("postg")
        files.where("models.path = :folder OR models.path LIKE :prefix ESCAPE '!'",
          folder: folder, prefix: "#{::ModelFile.sanitize_sql_like(prefix, "!")}%")
      else
        files.where("models.path = :folder OR SUBSTR(models.path, 1, :length) = :prefix",
          folder: folder, length: prefix.length, prefix: prefix)
      end
    end

    def with_type(files, type)
      categories = FILE_TYPES.fetch(type)
      extensions = (categories || FILE_TYPES.values.compact.flatten).flat_map { |category| ::MediaType.category_extensions(category) }
      return categories ? files.none : files if extensions.empty?

      patterns = extensions.uniq.map { |extension| "%.#{::ModelFile.sanitize_sql_like(extension.to_s.downcase, "!")}" }
      condition = Array.new(patterns.size, "LOWER(model_files.filename) LIKE ? ESCAPE '!'").join(" OR ")
      files.where(categories ? "(#{condition})" : "NOT (#{condition})", *patterns)
    end
  end
end
