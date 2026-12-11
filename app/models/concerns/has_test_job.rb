module HasTestJob
  extend ActiveSupport::Concern

  def test_job_id
    Redis.new(url: TeSS::Config.redis_url).get(test_job_id_key)
  end

  def test_job_id=(job_id)
    Redis.new(url: TeSS::Config.redis_url).set(test_job_id_key, job_id)
  end

  def test_job_status
    Sidekiq::Status::status(test_job_id)
  end

  def test_in_progress?
    [:queued, :working, :retrying].include?(test_job_status)
  end

  def test_results
    file = test_results_path
    if File.exist?(file)
      YAML.load(File.read(file),
                aliases: true,
                permitted_classes: Rails.application.config.active_record.yaml_column_permitted_classes)
    else
      nil
    end
  end

  def test_results=(results)
    File.open(test_results_path, 'w') do |file|
      file.write(deep_hashify(results).to_yaml)
    end
  end

  class_methods do
    def get_test_resource(type, params, **extras)
      klass = type.classify.constantize
      controller = "#{klass.name.pluralize}Controller".constantize
      c = controller.new
      c.define_singleton_method(:current_user) { nil } # user normally comes from request
      c.params = { klass.model_name.param_key => params }
      safe_params = c.send("#{klass.model_name.param_key}_params")

      if klass == ContentProvider
        resource = klass.new(safe_params.merge(extras))
        existing = ContentProvider.check_exists(resource)
        if existing
          existing.assign_attributes(safe_params.reject { |_field, value| value.blank? })
          return existing
        end
        return resource
      end

      provider_params = c.params[klass.model_name.param_key][:content_provider]
      if provider_params.present?
        provider = get_test_resource('content_providers', provider_params, user: extras[:user])
        extras[:content_provider] = provider if provider.persisted? || provider.valid?
      end
      klass.new(safe_params.merge(extras))
    end
  end

  private

  def test_job_id_key
    "#{model_name.singular}:#{id}:test_job_id"
  end

  def test_results_path
    path_id = Rails.env.test? ? "fakeid#{ENV['TEST_ENV_NUMBER']}_#{model_name.singular}_#{id}" : test_job_id
    dir = Rails.root.join('tmp', 'source_test_results')
    dir.mkpath
    dir.join("test_results_#{path_id}.yml")
  end

  def deep_hashify(params)
    if params.is_a?(ContentProvider)
      params = params.attributes.slice('title', 'url', 'description', 'image_url', 'content_provider_type',
                                       'keywords', 'node_id', 'contact').symbolize_keys
    end

    params = params.to_h if params.is_a?(OpenStruct) || params.is_a?(ActionController::Parameters)

    if params.is_a?(Hash)
      params.transform_values { |v| deep_hashify(v) }
    elsif params.is_a?(Array)
      params.map { |p| deep_hashify(p) }
    else
      params
    end
  end
end
