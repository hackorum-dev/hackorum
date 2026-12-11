module FeatureStats
  Cycle = Data.define(:key, :label, :starts_at, :ends_at) do
    def range = ends_at ? (starts_at...ends_at) : (starts_at..)
  end
end
