# frozen_string_literal: true

namespace :tess do
  desc 'Add or update today\'s row of dashboard metrics.'
  task :dashboard_metrics => [:environment] do |_t, args|
    path = ENV['DASHBOARD_METRICS_DIR'].presence || Rails.root.join('log', 'metrics')
    path = Pathname(path)
    files = []
    files += DashboardMetrics.update_csvs(path)
    if TeSS::Config.feature['spaces']
      files += DashboardMetrics.update_csvs(path.join('spaces', '_default'), metrics: DashboardMetrics.new(space: DefaultSpace.new))
      Space.find_each do |space|
        files += DashboardMetrics.update_csvs(path.join('spaces', space.host), metrics: DashboardMetrics.new(space: space))
      end
    end
    puts "Wrote dashboard metrics to:"
    files.each { |f| puts "  #{f}" }
    puts
  end
end
