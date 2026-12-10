# The helper for Events classes

require 'rss'

module EventsHelper
  def events_info
    I18n.t('info.events.description',
           link: I18n.t('info.events.link'),
           url: registering_resources_path(anchor: 'automatic'))
  end

  def google_calendar_export_url(event)
    dates = if event.all_day?
              # Need to add 1 day for all day events apparently
              "#{event.start.strftime('%Y%m%d')}/#{event.end.tomorrow.strftime('%Y%m%d')}"
            else
              "#{event.start_utc.strftime('%Y%m%dT%H%M00Z')}/#{event.end_utc.strftime('%Y%m%dT%H%M00Z')}"
            end

    location = if event.online?
                 'Online'
               else
                 [event.venue, event.city, event.country].join(', ')
               end

    event_params = {
      text: event.title,
      dates:,
      ctz: event.timezone,
      details: "#{event_url(event)}",
      location:,
      sf: true,
      output: 'xml'
    }

    "https://www.google.com/calendar/render?action=TEMPLATE&#{event_params.to_param}"
  end

  def ical_from_collection(events)
    cal = Icalendar::Calendar.new

    events.each do |event|
      cal.add_event(event.to_ical_event)
    end

    cal.to_ical
  end

  def rss_from_collection(events)
    RSS::Maker.make('0.91') do |maker|
      # see https://www.rssboard.org/rss-0-9-1-netscape
      # required fields
      maker.channel.description = "#{TeSS::Config.site['title_short']} #{describe_event_filters}"
      maker.channel.language = 'en'
      maker.channel.title = "#{TeSS::Config.site['title']} Event Feed"
      maker.channel.link = controller.request.url

      # optional fields
      # maker.channel.image = # to add later
      maker.channel.lastBuildDate = events.map(&:updated_at).max&.to_s
      maker.channel.webMaster = TeSS::Config.contact_email
      maker.channel.managingEditor = TeSS::Config.contact_email
      maker.image.url = image_url(TeSS::Config.site['logo'])
      maker.image.title = TeSS::Config.site['logo_alt']

      events.each do |event|
        maker.items.new_item do |item|
          # required fields
          item.title = event.title
          item.link = event_url(event)

          # optional fields
          description = ''
          description += (neatly_printed_date_range(event.start, event.end) + "\n\n") if event.start.present?
          description += (event.description + "\n\n") if event.description.present?
          description += event.organizer if event.organizer.present?
          item.description = description.to_s

          # we should think about our RSS feed updating rules. If a line of the event description
          # changes, do we repost it? I don't think so.
          # also this field is not in the specification...
          item.updated = event.updated_at.to_s
        end
      end
    end
  end

  def describe_event_filters
    if search_and_facet_params
      "Events filtered: #{search_and_facet_params.to_h.map { |k, v| "#{k}: #{v}" }.join(', ')}"
    else
      'Events'
    end
  end

  def csv_column_names
    %w[Title Organizer Start End ContentProvider]
  end

  def csv_from_collection(events)
    CSV.generate do |csv|
      csv << csv_column_names
      events.each do |event|
        csv << event.to_csv_event unless event.start.nil? or event.end.nil? or event.title.nil?
      end
    end
  end

  def google_maps_embed_api_tag(event)
    src = 'https://www.google.com/maps/embed/v1/place' +
          "?key=#{Rails.application.config.secrets.google_maps_api_key}" +
          "&q=#{event.latitude},#{event.longitude}"

    content_tag(:iframe, '', width: 400, height: 250, frameborder: 0, style: 'border: 0', class: 'google-map',
                             src:, allowfullscreen: true)
  end

  def map_javascript_api_tag(event)
    content_tag(:div, content_tag(:span, 'Loading map...'), id: 'map', class: 'event-map', data: {
                  'map-latitude': event.latitude,
                  'map-longitude': event.longitude,
                  'map-suggested-latitude': event.suggested_latitude,
                  'map-suggested-longitude': event.suggested_longitude,
                  'map-marker-title': event.title,
                  'map-provider': TeSS::Config.map_provider,
                  'map-suggested-marker-image': image_url('suggestion.png')
                })
  end

  DATE_STRF = '%-e %B %Y'
  TIME_STRF = '%H:%M'

  def neatly_printed_date_range(start, finish = nil)
    if start.blank?
      return 'No date given' if finish.blank?

      'No start date'

    else
      differing = []

      if finish.present? && (finish.to_date != start.to_date)
        differing << '%-e'
        if finish.month != start.month
          differing << '%B'
          differing << '%Y' if finish.year != start.year
        end
      end

      if finish.blank? || differing.empty?
        out = l(start, format: DATE_STRF)
        # Don't show time component if they are set to midnight since that is the default if no time specified.
        # Revisit this decision if any events start occurring at midnight (timezone issue?)!

        show_time = (start.hour != 0 || start.min != 0) || (finish.present? && (finish.hour != 0 || finish.min != 0))
        if show_time
          date_time_separator = if (I18n.locale.to_s == 'fr')
                                  ', '
                                else
                                  ' @ '
                                end
          out << "#{date_time_separator}#{l(start, format: TIME_STRF)}"
          out << " - #{l(finish, format: TIME_STRF)}" if finish && (finish.hour != start.hour || finish.min != start.min)
        end
        out
      elsif differing.any?
         "#{l(start, format: differing.join(' '))} - #{l(finish, format: DATE_STRF)}"
      end
    end
  end

  def approval_options_for_select_event
    Event::APPROVAL_STATUS.values.map { |status| [t("events.approval_status.#{status}"), status] }
  end

  def event_enabled_badge(enabled)
    content_tag(:span, enabled ? 'Enabled' : 'Disabled', class: "label label-#{enabled ? 'success' : 'danger'}")
  end

  def normalized_icu_timezone(name, time=nil)
    # Get more standardized name from TZinfo...
    # The "time" is usually set to the start time of the event
    time ||= Time.now

    tz_name = ActiveSupport::TimeZone[name]&.tzinfo&.name

    return nil unless tz_name

    # The ICU library we use wants underscores not spaces ...
    tz_name = tz_name.gsub(' ', '_')
    formatter = ICU::TimeFormatting.create(locale: I18n.locale.to_s,
                                           zone: tz_name,
                                           skeleton: '%zzzz')
    formatter.format(time)
  end

end
