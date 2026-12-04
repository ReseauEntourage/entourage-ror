module SupervisionHelper
  def sv_time(time)
    time ? l(time.in_time_zone, format: :short) : '—'
  end

  def sv_number(number)
    number.nil? ? '—' : number_with_delimiter(number)
  end

  # "<= 300 ms": the upper bound of a duration bucket (see Supervision::RequestTimings)
  def sv_limit(ms)
    return '—' if ms.nil?
    return "> #{Supervision::RequestTimings::EDGES.last / 1000} s" if ms == Float::INFINITY

    ms >= 1000 ? "≤ #{(ms / 1000.0).round(1)} s" : "≤ #{ms} ms"
  end

  def sv_mean(ms)
    return '—' if ms.nil?

    ms >= 1000 ? "#{(ms / 1000.0).round(1)} s" : "#{ms} ms"
  end

  def sv_percent(part, total)
    total.to_i.zero? ? '—' : "#{(part * 100.0 / total).round(1)} %"
  end

  def sv_duration(seconds)
    return '—' if seconds.nil?

    seconds = seconds.to_i
    return "#{seconds} s" if seconds < 120
    return "#{seconds / 60} min" if seconds < 7200

    "#{seconds / 3600} h"
  end

  # a cell of a table read from the database (numerics come back as BigDecimal)
  def sv_cell(value)
    case value
    when Time, ActiveSupport::TimeWithZone then sv_time(value)
    when Integer then number_with_delimiter(value)
    when BigDecimal, Float then number_with_delimiter(value.to_f.round(2).to_s.sub(/\.0\z/, ''))
    else value
    end
  end

  # the back-office page of a record, when there is one
  def sv_record_link(type, id)
    label = "#{type} ##{id}"
    path = case type
           when 'User' then edit_admin_user_path(id)
           when 'Outing', 'Entourage' then edit_admin_entourage_path(id)
           end

    path ? link_to(label, path) : label
  end

  def sv_header(title, report, intro: nil)
    content_tag(:div, class: 'h1', style: 'display: flex; align-items: center; gap: 12px') do
      safe_join([content_tag(:div, title), (render('admin/supervision/state', state: report.state) if report)])
    end + (intro ? content_tag(:p, intro, class: 'text-muted') : ''.html_safe)
  end
end
