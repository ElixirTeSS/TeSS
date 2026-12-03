module HasLinkMonitor
  extend ActiveSupport::Concern

  included do
    has_one :link_monitor, as: :lcheck, dependent: :destroy, inverse_of: :link_checkable
  end

  class_methods do
    def with_dead_links
      joins(:link_monitor).where('fail_count >= ?', LinkMonitor::FAILURE_THRESHOLD)
    end
  end

  def dead_link?
    link_monitor&.failing?
  end
end
