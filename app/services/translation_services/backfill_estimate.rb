module TranslationServices
  # What would it cost to translate the history that has no translation (the months during which the scraping of
  # translate.google.com failed)? `rake translations:backfill_estimate`
  #
  # READ ONLY and AGGREGATES ONLY: nothing but counts and sums of lengths comes out (no id, no content, no user). The
  # texts, and what misses a translation, are those of TranslationServices::Backlog (the current rules of Translatable).
  class BackfillEstimate
    Month = Struct.new(:month, :lines, keyword_init: true) do
      def records
        lines.sum(&:records)
      end

      def incomplete
        lines.sum(&:incomplete)
      end

      def billed
        lines.sum(&:billed)
      end
    end

    # @param months complete months before the current one, plus the current one so far
    def self.call(months: 12, now: Time.zone.now)
      new(months: months, now: now).call
    end

    def initialize(months:, now:)
      @months = months
      @now = now
    end

    # @return [Hash] months: [Month] (lines: [Backlog::Line]), the oldest first; then the cumulative backfill, from the
    #   most recent month back: { months_back => { billed:, cost: } }
    def call
      lines = Backlog.new(from: month_starts.first, to: @now).lines

      months = month_starts.map do |start|
        Month.new(month: start.to_date, lines: lines.select { |line| line.month == start.to_date })
      end

      { months: months, cumulative: cumulative(months) }
    end

    # the months, the oldest first; the last one is the current month, so far
    def month_starts
      @month_starts ||= (0...@months).map { |ago| (@now - ago.months).beginning_of_month }.reverse
    end

    private

    # the cost of translating the last N months (the most recent first): the free tier is monthly and the backfill
    # is a single month of usage, so it is deducted once
    def cumulative months
      total = 0

      months.reverse.each_with_index.to_h do |month, index|
        total += month.billed

        [index + 1, { billed: total, cost: CostEstimate.cost(total) }]
      end
    end
  end
end
