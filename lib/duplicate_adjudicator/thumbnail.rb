# frozen_string_literal: true

require "digest"
require "json"
require "open3"
require "pathname"
require "securerandom"

module DuplicateAdjudicator
  # Small copies of previews, kept on the server's own disk. Queue rows show them at 44 pixels, so sending
  # Manyfold's larger previews from the library each time is slow, above all from a network share.
  class Thumbnail
    PIXELS = 96
    # Formats recognized by their first bytes. Names are no guide: Manyfold saves the PNG render of an STL file as
    # render.stl. The format is always named for ImageMagick, so it never picks one itself.
    SIGNATURES = {"png" => /\A\x89PNG\r\n/n, "jpeg" => /\A\xFF\xD8\xFF/n, "gif" => /\AGIF8/n,
                  "webp" => /\ARIFF.{4}WEBP/mn}.freeze
    IMAGE_EXTENSIONS = %w[png jpg jpeg gif webp].freeze
    LIMITS = %w[-limit time 10 -limit memory 256MiB -limit map 256MiB -limit disk 0 -limit thread 1].freeze

    # The preview to shrink, or nil if the file has none that is small enough to read quickly.
    def self.for(file, root:)
      derivatives = file.attachment_attacher.derivatives
      if file.has_render?
        new(derivatives[:render], "render", file.digest, root)
      elsif file.is_image? && (preview = derivatives[:preview])
        new(preview, "preview", file.digest, root)
      elsif file.is_image? && file.size.to_i < 1024 * 1024 && IMAGE_EXTENSIONS.include?(file.extension.to_s.downcase)
        new(file.attachment, "original", file.digest, root) if file.attachment
      end
    end

    # ImageMagick 7 is magick, and version 6 is convert.
    def self.command
      return @command if defined?(@command)

      folders = ENV["PATH"].to_s.split(File::PATH_SEPARATOR)
      @command = %w[magick convert].find { |name| folders.any? { |folder| File.executable?(File.join(folder, name)) } }
    end

    def initialize(source, kind, digest, root)
      @source = source
      @key = Digest::SHA256.hexdigest(JSON.generate([PIXELS, digest, kind, source.size]))
      @path = Pathname.new(root).join(@key.first(2), "#{@key}.png")
    end

    # Changes when the picture does, so browsers can keep each one.
    def version = @key.first(16)

    # The image, its type, and whether it is the small copy. Returns nil if it is not an image browsers show.
    def read
      [File.binread(@path), "image/png", true]
    rescue SystemCallError
      original = @source.open { |io| io.read }.b
      format = SIGNATURES.find { |_, signature| signature.match?(original) }&.first
      return unless format

      small = shrink(original, format)
      return [original, "image/#{format}", false] unless small

      save(small)
      [small, "image/png", true]
    end

    private

    def shrink(image, format)
      command = self.class.command
      return unless command

      output, _, status = Open3.capture3(command, *LIMITS, "#{format}:-[0]", "-auto-orient", "-thumbnail",
        "#{PIXELS}x#{PIXELS}>", "png:-", stdin_data: image, binmode: true)
      output if status.success? && !output.empty?
    rescue SystemCallError
      nil
    end

    # Without a saved copy, the next request makes it again.
    def save(image)
      @path.dirname.mkpath
      temporary = @path.dirname.join(".#{SecureRandom.uuid}")
      File.binwrite(temporary, image)
      File.rename(temporary, @path)
    rescue SystemCallError
      nil
    end
  end
end
