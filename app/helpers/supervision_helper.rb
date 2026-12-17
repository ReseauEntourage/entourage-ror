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

  # a value of Supervision::History, in the unit of its indicator
  def sv_measure(value, unit)
    return '—' if value.nil?

    case unit
    when :percent then "#{number_with_precision(value, precision: 2, strip_insignificant_zeros: true)} %"
    when :ms then sv_mean(value.round)
    when :seconds then sv_duration(value)
    when :bytes then number_to_human_size(value)
    else number_with_delimiter(value.round)
    end
  end

  # a day or an hour of Supervision::History
  def sv_period(period)
    period.is_a?(Date) ? l(period, format: '%a %d/%m') : l(period, format: '%a %d/%m %Hh')
  end

  # The page itself with the history by day (+by+ nil) or by hour ('heure'), its other parameters kept
  def sv_history_path(by, anchor)
    query = request.query_parameters.except('historique')
    query['historique'] = by if by

    "#{request.path}#{"?#{query.to_query}" if query.any?}##{anchor}"
  end

  # The evolution of a Supervision::History::Series over +periods+ (days or hours, any order), as a small
  # line: oldest on the left, the most recent value marked. Each period has a tooltip (its date and value);
  # a period without a measure breaks the line. Scaled between the lowest and the highest value shown. By
  # hour, a light line marks each midnight.
  def sv_sparkline(series, periods, width: 150, height: 32)
    periods = periods.sort
    measures = series.measures
    known = periods.select { |period| measures.key?(period) }
    return content_tag(:span, '—', class: 'text-muted') if known.empty?

    padding = 4.0
    low, high = measures.values_at(*known).minmax
    step = (width - (2 * padding)) / [periods.size - 1, 1].max
    position = periods.each_with_index.to_h
    x = ->(period) { (padding + (position.fetch(period) * step)).round(1) }
    y = ->(value) { (high == low ? height / 2.0 : padding + ((height - (2 * padding)) * (high - value) / (high - low))).round(1) }

    marks = periods.select { |period| period.is_a?(Time) && period.hour.zero? }.map do |midnight|
      tag.line(x1: x.call(midnight), x2: x.call(midnight), y1: 0, y2: height, stroke: '#e5e5e5', 'stroke-width': 1)
    end
    # consecutive periods with a measure make one segment
    periods.slice_when { |a, b| measures.key?(a) != measures.key?(b) }.select { |run| measures.key?(run.first) }.each do |run|
      marks << if run.size == 1
                 tag.circle(cx: x.call(run.first), cy: y.call(measures[run.first]), r: 2, fill: '#8c8c8c')
               else
                 tag.polyline(points: run.map { |period| "#{x.call(period)},#{y.call(measures[period])}" }.join(' '),
                              fill: 'none', stroke: '#8c8c8c', 'stroke-width': 2, 'stroke-linejoin': 'round', 'stroke-linecap': 'round')
               end
    end
    marks << tag.circle(cx: x.call(known.last), cy: y.call(measures[known.last]), r: 3.5, fill: '#337ab7', stroke: '#fff', 'stroke-width': 2)
    # hover: one band per period, wider than the mark
    marks += periods.map do |period|
      content_tag(:rect, content_tag(:title, "#{sv_period period} : #{sv_measure(measures[period], series.unit)}"),
                  x: (x.call(period) - (step / 2)).round(1), y: 0, width: step.round(2), height: height, fill: 'transparent')
    end

    label = "#{series.label} : de #{sv_measure(low, series.unit)} à #{sv_measure(high, series.unit)} sur #{periods.first.is_a?(Date) ? "#{periods.size} jours" : "#{periods.size} heures"}"
    content_tag(:svg, safe_join(marks), width: width, height: height, viewBox: "0 0 #{width} #{height}",
                                        role: 'img', 'aria-label': label, style: 'display: block; overflow: visible')
  end

  def sv_header(title, report, intro: nil)
    content_tag(:div, class: 'h1', style: 'display: flex; align-items: center; gap: 12px') do
      safe_join([content_tag(:div, title), (render('admin/supervision/state', state: report.state) if report)])
    end + (intro ? content_tag(:p, intro, class: 'text-muted') : ''.html_safe)
  end
end
