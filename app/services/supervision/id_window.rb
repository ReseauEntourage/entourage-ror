module Supervision
  # Bounds a time window by primary key values.
  #
  # Several supervised tables (rpush_notifications, sms_deliveries, users...) have no
  # index on created_at, so "the last 24 hours" would read the whole table. Ids grow
  # with time, so the first id of the window is found by a binary search on the
  # primary key (about 25 index lookups, whatever the size of the table), and the
  # analysis is then restricted to `id BETWEEN first AND last`.
  #
  #   window = Supervision::IdWindow.since(SmsDelivery, 7.days.ago)
  #   SmsDelivery.where(id: window.range) if window
  #
  # max_rows caps the window to the N most recent rows, which keeps the cost bounded
  # when the volume is much higher than expected.
  class IdWindow
    attr_reader :first_id, :last_id

    def initialize(first_id, last_id)
      @first_id = first_id
      @last_id = last_id
    end

    def range
      first_id..last_id
    end

    def size
      last_id - first_id + 1
    end

    # nil when the table has no row since +time+
    def self.since(model, time, column: :created_at, max_rows: nil)
      scope = model.unscoped
      last = scope.order(id: :desc).limit(1).pick(:id, column)
      return unless last && last[1] && last[1] >= time

      min_id = scope.order(:id).limit(1).pick(:id)
      first_id = search(scope, min_id, last[0], time, column)
      first_id = [first_id, last[0] - max_rows + 1].max if max_rows

      new(first_id, last[0])
    end

    # P(x) = "the first row whose id is >= x is not older than time" only goes from false
    # to true as x grows: binary search of the smallest x, then the first existing id from x
    def self.search(scope, low, high, time, column)
      while low < high
        mid = (low + high) / 2

        value = scope.where('id >= ?', mid).order(:id).limit(1).pick(column)

        if value && value >= time # a row without date counts as old
          high = mid
        else
          low = mid + 1
        end
      end

      scope.where('id >= ?', low).order(:id).limit(1).pick(:id)
    end
    private_class_method :search
  end
end
