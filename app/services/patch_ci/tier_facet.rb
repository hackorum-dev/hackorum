module PatchCi
  # A patch_branches tier /ci/branches can show, filter and count. Subclasses
  # set TIERS, COLUMN (the select alias) and BLIND (the tier every row gets
  # without a repo state), and write dated_sql.
  class TierFacet
    def initialize(repo_state: PatchCiRepoState.current)
      @repo_state = repo_state
    end

    # selects the star too, so this works standalone and not just composed
    # onto BranchHealth#with_bucket - a bare select() would drop it and the
    # row would raise MissingAttributeError at render time
    def with_tier(relation)
      relation.select(PatchBranch.arel_table[Arel.star], Arel.sql("(#{tier_sql}) AS #{self.class::COLUMN}"))
    end

    def filter(relation, tiers)
      tiers = Array(tiers).map(&:to_s) & self.class::TIERS
      return relation if tiers.empty?
      relation.where("#{tier_sql} IN (?)", tiers)
    end

    # one grouped count instead of one query per tier. No repo state is
    # handled before grouping: a bare string constant in GROUP BY is an
    # ordinal reference to Postgres, not a literal
    def counts(relation)
      zero = self.class::TIERS.index_with { 0 }
      return zero.merge(self.class::BLIND => relation.count) unless @repo_state
      zero.merge(relation.group(Arel.sql(tier_sql)).count.transform_keys(&:to_s))
    end

    private

    # memoized: one instance = one request = one consistent snapshot
    def tier_sql
      @tier_sql ||= @repo_state ? dated_sql : "'#{self.class::BLIND}'"
    end
  end
end
