class CreateSupervisionMeasures < ActiveRecord::Migration[7.1]
  def change
    # One number per indicator of the supervision pages and per day (Paris time), to show how it
    # evolves from day to day (Supervision::History). Written at each computation of an analysis
    # (hourly): the row of the day is overwritten, or keeps the maximum. About 60 rows a day, kept.
    create_table :supervision_measures do |t|
      t.string :source, null: false
      t.string :metric, null: false
      t.date :day, null: false
      t.float :value, null: false
      t.datetime :measured_at, null: false

      t.index [:source, :metric, :day], unique: true
    end

    # The same, per hour (the start of the hour), for the indicators that mean something hour by hour
    # (queues, connections, PostgreSQL counters, response times). About 600 rows a day, deleted after
    # 30 days by the scheduled task (Supervision::History.purge).
    create_table :supervision_hourly_measures do |t|
      t.string :source, null: false
      t.string :metric, null: false
      t.datetime :hour, null: false
      t.float :value, null: false
      t.datetime :measured_at, null: false

      t.index [:source, :metric, :hour], unique: true
    end
  end
end
