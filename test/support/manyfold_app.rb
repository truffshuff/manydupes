# frozen_string_literal: true

# A small Rails app with the parts of Manyfold that ManyDupes uses. It mounts the real engine, so tests
# exercise its routes, queries, views, and scripts. Keep these stand-ins in step with Manyfold.
ENV["RAILS_ENV"] = "test"

require "fileutils"
require "tmpdir"

SANDBOX = Pathname.new(Dir.mktmpdir("manydupes-app")).realpath
Minitest.after_run { FileUtils.remove_entry(SANDBOX) }
ENV["DUPLICATE_ADJUDICATOR_REVIEW_ROOT"] = SANDBOX.join("reviews").to_s
ENV["DUPLICATE_ADJUDICATOR_BACKUP_ROOT"] = SANDBOX.join("duplicates").to_s
ENV["DATABASE_URL"] = "sqlite3:#{SANDBOX.join("test.sqlite3")}?timeout=5000"

require "rails"
require "active_record/railtie"
require "action_controller/railtie"
require "action_view/railtie"
require "active_job/railtie"
require "pundit"

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)

class PluginManager
  def self.register(*) = nil
end

module Components
  module DuplicateAdjudicator; end

  class Base; end
end

require "duplicate_adjudicator"
require_relative "../../app/components/duplicate_adjudicator/nav_link"

class ManyfoldApp < Rails::Application
  config.root = SANDBOX
  config.load_defaults 8.1
  config.eager_load = false
  config.logger = Logger.new(ENV["TEST_LOG"] || File::NULL)
  config.hosts.clear
  config.active_job.queue_adapter = ENV.fetch("TEST_QUEUE", "async").to_sym
  config.paths["app/views"] = File.expand_path("views", __dir__)
  config.secret_key_base = "test" * 16
  config.action_dispatch.show_exceptions = :none
  config.action_controller.allow_forgery_protection = true
  config.i18n.raise_on_missing_translations = true
end

module MediaType
  EXTENSIONS = {model: %w[stl obj 3mf], slicer: %w[gcode], image: %w[png jpg], document: %w[txt pdf], archive: %w[zip], video: %w[mp4]}.freeze

  def self.category_extensions(category) = EXTENSIONS.fetch(category)
end

class SiteSettings
  class << self
    attr_accessor :demo

    def demo_mode_enabled? = demo
  end
end

class ApplicationRecord < ActiveRecord::Base
  self.abstract_class = true
  before_create { self.public_id ||= SecureRandom.alphanumeric(8).downcase if has_attribute?(:public_id) }

  def to_param = public_id
end

class User
  attr_reader :id

  # Background jobs look the account up again.
  def self.find(id) = [ApplicationController.user, new(id)].compact.find { |user| user.id == id }

  def initialize(id, admin: true)
    @id = id
    @admin = admin
  end

  def is_administrator? = @admin
end

class Library < ApplicationRecord
  has_many :models

  def storage_key = "library-#{id}"
end

class Collection < ApplicationRecord
  has_and_belongs_to_many :models
end

class Model < ApplicationRecord
  belongs_to :library
  has_many :model_files
  has_and_belongs_to_many :collections
  scope :local, -> { all }
end

class ModelFile < ApplicationRecord
  Attachment = Struct.new(:id, :storage_key, :path) do
    def open(**) = File.open(path, "rb") { |file| yield file }
  end
  Attacher = Struct.new(:derivatives)
  # Manyfold stores the PNG render of model.stl as render.stl.
  Derivative = Struct.new(:extension, :content) do
    def size = content.bytesize

    def open(**) = yield(StringIO.new(content))
  end

  class << self
    attr_accessor :render
  end

  belongs_to :model
  scope :without_special, -> { where.not(filename: ["datapackage.json"]) }

  def extension = File.extname(filename).delete(".").downcase
  def is_image? = MediaType.category_extensions(:image).include?(extension)
  def is_3d_model? = MediaType.category_extensions(:model).include?(extension)
  def is_slicer_file? = MediaType.category_extensions(:slicer).include?(extension)
  def has_render? = !ModelFile.render.nil? && is_3d_model?
  def attachment_attacher = Attacher.new(has_render? ? {render: Derivative.new(extension, ModelFile.render)} : {})
  def path_within_library = File.join(model.path, filename)
  def full_path = File.join(model.library.path, path_within_library)
  def exists_on_storage? = File.exist?(full_path)
  def attachment = Attachment.new(path_within_library, model.library.storage_key, full_path)
end

class Problem < ApplicationRecord
  belongs_to :problematic, polymorphic: true
  default_scope { where(ignored: false) }
  scope :including_ignored, -> { unscope(where: :ignored) }
  enum :category, [:missing, :empty, :destination_exists, :nesting, :inefficient, :duplicate]
end

class ApplicationPolicy
  Scope = Struct.new(:user, :scope) do
    def resolve = scope.all
  end

  def initialize(user, record)
    @user = user
  end

  def index? = @user.is_administrator?
  def update? = @user.is_administrator?
end
[:Library, :Collection, :Model, :ModelFile, :Problem].each { |name| Object.const_set("#{name}Policy", Class.new(ApplicationPolicy)) }

class ApplicationController < ActionController::Base
  include Pundit::Authorization

  class << self
    attr_accessor :user
  end

  after_action :verify_authorized, except: :index
  after_action :verify_policy_scoped, only: :index
  layout "application"
  helper_method :current_user

  def current_user = ApplicationController.user

  def authenticate_admin_user!
    render plain: "401 Unauthorized", status: :unauthorized unless current_user&.is_administrator?
  end
end

class ApplicationJob < ActiveJob::Base
end

class StubsController < ActionController::Base
  def show = render(plain: "Manyfold page")

  # A one-pixel image stands in for previews.
  def file = send_data("GIF89a\x01\x00\x01\x00\x80\x00\x00\x99\x99\xAA\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;".b, type: "image/gif", disposition: "inline")
end

ManyfoldApp.initialize!
ManyfoldApp.routes.draw do
  mount DuplicateAdjudicator::Engine => "/duplicate_adjudicator"
  resources(:models, controller: "stubs", only: :show) { resources :model_files, controller: "stubs", only: :show, action: :file }
  resources :collections, controller: "stubs", only: :show
  get "problems", to: "stubs#show", as: :problems
  get "favicon.ico", to: "stubs#file"
end

ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define do
  create_table(:libraries) { |t| t.string :public_id, :name, :path, :storage_service }
  create_table(:collections) { |t| t.string :public_id, :name }
  create_table(:models) do |t|
    t.string :public_id, :name, :path
    t.integer :library_id, :preview_file_id, :entrypoint_id
  end
  create_table(:collections_models, id: false) { |t| t.integer :collection_id, :model_id }
  create_table(:model_files) do |t|
    t.string :public_id, :filename, :digest
    t.integer :model_id, :size
    t.boolean :presupported
    t.index :digest
  end
  create_table(:problems) do |t|
    t.string :public_id, :problematic_type
    t.integer :problematic_id, :category
    t.boolean :ignored, :in_progress, default: false, null: false
  end
end

PIXEL = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x99\x99\xAA\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;".b.freeze

# Builds real files on disk with matching index records.
module LibraryFixtures
  def setup
    super
    [Problem, ModelFile, Model, Collection, Library].each { |record| record.unscoped.delete_all }
    %w[library reviews duplicates].each { |name| FileUtils.rm_rf(SANDBOX.join(name)) }
    SANDBOX.join("library").mkpath
    @library = Library.create!(name: "Prints", path: SANDBOX.join("library").to_s, storage_service: "filesystem")
    ApplicationController.user = User.new(1)
    SiteSettings.demo = false
    ModelFile.render = nil
  end

  # Adds one file per path. Each file is in its own model and has an open warning unless warnings is false.
  def duplicate(*paths, content: paths.first, warnings: true)
    paths.map do |path|
      disk = SANDBOX.join("library", path)
      disk.dirname.mkpath
      disk.binwrite(content)
      folder = File.dirname(path)
      model = Model.find_or_create_by!(library: @library, path: folder) { |record| record.name = File.basename(folder) }
      file = ModelFile.create!(model: model, filename: File.basename(path), size: content.bytesize, digest: Digest::SHA512.hexdigest(content))
      Problem.create!(problematic: file, category: :duplicate) if warnings
      file
    end
  end

  def inode(file) = File.stat(file.full_path).ino

  def acknowledge(files)
    Problem.where(problematic_id: files.map(&:id)).update_all(ignored: true)
  end
end
