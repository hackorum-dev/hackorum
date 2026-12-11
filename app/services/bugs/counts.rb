module Bugs
  # The one rule for open and closed bug counts. Open: a visible confirmed
  # bug not fixed yet, the bug dashboard's closure=open. Closed: fixed, the
  # bug dashboard's closure=fixed. A cycle narrows open to reported in it and
  # closed to fixed in it.
  class Counts
    OPEN_SQL = "bug_states.verdict = 'confirmed_bug' AND bt.fixed_at IS NULL".freeze

    def initialize(visibility, topics: nil, cycle: nil)
      @visibility = visibility
      @topics = topics
      @cycle = cycle
    end

    # BugStates, bug_threads joined as bt
    def open
      rel = Closure.join(@visibility.states).where(OPEN_SQL)
      rel = rel.where(topic_id: @topics) if @topics
      @cycle ? rel.where(bt: { reported_at: @cycle.range }) : rel
    end

    # BugThreads. A fixed thread nobody triaged counts; a human non-bug
    # call, unpublished triage or a hold hides it
    def closed
      rel = @cycle ? BugThread.where(fixed_at: @cycle.range) : BugThread.where.not(fixed_at: nil)
      rel = rel.where(topic_id: @topics) if @topics
      rel = rel.where.not(topic_id: ClassificationState.hiding_bugs.select(:topic_id))
      return rel if @visibility.admin?

      rel.where.not(topic_id: BugState.where.not(topic_id: @visibility.states.select(:topic_id)).select(:topic_id))
         .where.not(topic_id: TriageHold.active.select(:topic_id))
    end
  end
end
