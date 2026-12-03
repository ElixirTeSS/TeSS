require 'csv'

class DashboardMetrics
  METRIC_GROUPS = {
    'stats' => {
      "Accesses per month (avg)" => :monthly_visits,
      "Upcoming events" => :upcoming_event_count,
      "Events in last 12 months" => :events_last_12m_count,
      "Past events" => :past_event_count,
      "Materials in last 12 months" => :materials_last_12m_count,
      "Materials" => :materials_count,
      "Learning Paths" => :learning_paths_count,
      "Content providers" => :content_providers_count,
      "Nodes" => :nodes_count,
      "% scraped content" => :scraped_content,
      "Ingestion sources" => :sources_count,
      "Users with linked ORCID" => :user_orcid_count,
      "Materials crediting someone with an ORCID" => :material_orcid_creator_count,
      "Uptime" => :blank,
      "Events with dead links" => -> { dead_link_count(events) },
      "Materials with dead links" => -> { dead_link_count(materials) }
    }
  }

  def self.update_csvs(directory, date: Date.current, metrics: new)
    directory = Pathname(directory)
    files = []
    METRIC_GROUPS.each do |file, metric_group|
      file = "#{file}.csv"
      path = directory.join(file)
      row = metrics.row(date, metric_group)
      existing = path.exist? ? CSV.read(path, headers: true) : nil
      rows = existing ? existing.map(&:to_h) : []
      # Keep any columns we no longer compute (e.g. renamed metrics) at the end, so no data is lost
      headers = ['date'] | metric_group.keys | (existing&.headers&.compact || [])
      rows.reject! { |r| r['date'] == row['date'] }
      rows << row
      rows.sort_by! { |r| r['date'].to_s }

      FileUtils.mkdir_p(path.dirname)
      tmp = path.sub_ext("#{path.extname}.tmp")
      CSV.open(tmp, 'w') do |csv|
        csv << headers
        rows.each { |r| csv << headers.map { |h| r[h] } }
      end
      File.rename(tmp, path)
      files << path
    end

    files
  end

  def row(date = @now.to_date, metric_group)
    data = metric_group.transform_values do |method|
      next nil unless method

      begin
      v = method.is_a?(Symbol) ? send(method) : instance_exec(&method)
      rescue StandardError => e
        @logger.error("#{e.class}: #{e.message}")
        @logger.error(e.backtrace.join("\n")) if e.backtrace&.any?
        v = 'ERROR'
      end
      v.is_a?(Float) ? v.round(2) : v
    end
    { 'date' => date.iso8601 }.merge(data)
  end

  ALL_SPACES = GlobalSpace.new

  def initialize(now: Time.current, logger: Rails.logger, space: ALL_SPACES)
    @now = now
    @logger = logger
    @space = space
  end

  def monthly_visits
    return blank unless @space.global?
    Ahoy::Event.where(name: 'Visited Link', time: last_12m).count.to_f / 12
  end

  def upcoming_event_count
    upcoming_events.count
  end

  def events_last_12m_count
    events.where(created_at: last_12m).count
  end

  def past_event_count
    past_events.count
  end

  def materials_last_12m_count
    materials.where(created_at: last_12m).count
  end

  def materials_count
    materials.count
  end

  def learning_paths_count
    learning_paths.count
  end

  def content_providers_count
    content_providers.count
  end

  def nodes_count
    nodes.count
  end

  def scraped_content
    resource_totals = ((materials.count) + (events.count))
    return 0 if resource_totals.zero?
    ((materials.where(scraper_record: true).count) + events.where(scraper_record: true).count).to_f / resource_totals * 100
  end

  def user_orcid_count
    User.includes(:profile).where.not('profiles.orcid' => nil).where('profiles.orcid_authenticated' => true).count
  end

  def material_orcid_creator_count
    materials.includes(:people).where.not('people.orcid' => nil).count
  end

  def blank
    '-'
  end

  def sources_count
    sources.count
  end

  private

  def last_12m
    (@now - 12.months)..@now
  end

  def materials
    @space.materials.from_verified_users
  end

  def events
    @space.events.from_verified_users
  end

  def upcoming_events
    events.not_finished
  end

  def past_events
    events.finished
  end

  def learning_paths
    @space.learning_paths
  end

  def sources
    @space.sources
  end

  def content_providers
    ContentProvider.from_verified_users
  end

  def nodes
    Node
  end

  def dead_link_count(type)
    type.with_dead_links.count
  end
end
