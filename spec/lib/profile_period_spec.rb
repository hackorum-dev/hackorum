require "rails_helper"

RSpec.describe ProfilePeriod do
  it "spans a recent duration up to today" do
    travel_to Time.zone.local(2026, 1, 5, 12) do
      period = described_class.recent(30.days)

      expect(period.range).to eq(Date.new(2025, 12, 6)..Date.new(2026, 1, 5))
      expect(period.to_h).to eq(type: :recent, start_date: Date.new(2025, 12, 6), end_date: Date.new(2026, 1, 5))
    end
  end

  it "covers a whole year and keeps the bounds in to_h" do
    period = described_class.year(2024)

    expect(period.range).to eq(Date.new(2024, 1, 1)..Date.new(2024, 12, 31))
    expect(period.to_h).to eq(type: :year, year: 2024, start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 12, 31))
  end

  it "spans seven days from the week grid start, into the previous year for week 1" do
    start_date = WeekCalculation.week_start_date(2026, 1, WeekCalculation::DEFAULT_WEEK_START)
    period = described_class.week(2026, 1, WeekCalculation::DEFAULT_WEEK_START)

    expect(period.range).to eq(start_date..(start_date + 6))
    expect(start_date).to be < Date.new(2026, 1, 1)
    expect(described_class.week(2026, 3, 0).range.first.wday).to eq(0)
  end

  it "ends a month on its last day and a day on itself" do
    expect(described_class.month(2024, 2).range).to eq(Date.new(2024, 2, 1)..Date.new(2024, 2, 29))
    expect(described_class.day(Date.new(2026, 3, 15)).range).to eq(Date.new(2026, 3, 15)..Date.new(2026, 3, 15))
  end
end
