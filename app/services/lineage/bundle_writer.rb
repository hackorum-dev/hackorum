module Lineage
  # database half of a bundle; returns the index the ingestor needs
  class BundleWriter
    OTHER_THREAD_MODES = %w[trailer discussion update].freeze

    def initialize(run:, topic:, candidates:, mode:, base_run: nil)
      @run = run
      @topic = topic
      @candidates = candidates
      @mode = mode
      @base_run = base_run
    end

    def call(dir)
      # read first: mail listed here was in the database when the bundle was built
      patch_mail_ids = @topic.messages.where(is_patch_submission: true).order(:id).pluck(:id)
      patchsets = PatchsetEnumerator.new(@topic).call(File.join(dir, "patchsets"))
      branches = existing_branches(patchsets)
      fresh = @base_run && Updates.new_patchset_ids(@base_run, patchsets.map(&:message))
      pairs = TriangleBuilder.new(@topic, patchsets).call
      pairs = pairs.select { |p| fresh.include?(p[:later_message_id]) || fresh.include?(p[:earlier_message_id]) } if fresh
      entries = with_other_threads(with_reviewers(fold_backports(all_candidates)))
      previous = (@base_run || PatchsetRun.current_for(@topic.id))&.raw_result&.except("update")
      last_id = JobBundle.new(run: @run, topic: @topic, patchsets: patchsets, candidates: entries, pairs: pairs,
                              branches: branches, previous: previous, mode: @mode, base_run: @base_run,
                              new_patchset_ids: fresh).write(dir)
      index = { "mode" => @mode, "through_message_id" => last_id,
                "patchsets" => patchsets.map { |p|
                  { "message_id" => p.message.id }.merge(fresh ? { "new" => fresh.include?(p.message.id) } : {})
                },
                "candidates" => entries.map { |c|
                  { "sha" => c[:commit].sha, "origin" => c[:origin],
                    "backports" => c[:backports].map(&:sha), "reviewers" => c[:reviewers],
                    "committer_reviewers" => c[:committer_reviewers] }
                    .merge(c.key?(:other_threads) ? { "other_threads" => compact_threads(c[:other_threads]) } : {})
                    .merge(c[:recheck] ? { "recheck" => true } : {})
                },
                "patch_mail_ids" => patch_mail_ids }
      index.merge!("base_run_id" => @base_run.id, "since_message_id" => @base_run.through_message_id) if @base_run
      index
    end

    private

    def existing_branches(patchsets)
      PatchBranch.where(message_id: patchsets.map { |p| p.message.id }).index_by(&:message_id)
                 .transform_values { |r| summarize(r) }
    end

    def summarize(row)
      { status: row.status, base_sha: row.base_sha, on_master: row.on_master,
        base_source: row.base_source, failure_stage: row.failure_stage,
        branch_name: row.branch_name, lineage_only: row.lineage_only }
    end

    # the ingestor drops llm links for commits this run did not judge, so every
    # currently linked commit must be judged again; an update keeps them as they are
    def all_candidates
      return @candidates if %w[lineage update].include?(@mode)

      known = @candidates.map { |c| c[:commit].id }.to_set
      previous = Commit.where(id: CommitTopic.llm.where(topic_id: @topic.id).select(:commit_id))
                       .reject { |c| known.include?(c.id) }
                       .map { |c| { commit: c, origin: "previous", overlap: nil } }
      @candidates + previous
    end

    # a backport folds into its canonical commit when that is a candidate too,
    # otherwise it stays a candidate of its own
    def fold_backports(candidates)
      by_sha = candidates.index_by { |c| c[:commit].sha }
      groups = candidates.group_by { |c|
        parent = c[:commit].cherry_picked_from_sha
        by_sha.key?(parent) ? parent : c[:commit].sha
      }
      groups.map do |sha, members|
        canonical = by_sha[sha]
        origin = members.any? { |m| m[:origin] == "trailer" } ? "trailer" : canonical[:origin]
        canonical.merge(origin: origin, backports: members.map { |m| m[:commit] } - [ canonical[:commit] ],
                        recheck: members.any? { |m| m[:recheck] })
                 .tap { |h| h.delete(:recheck) unless h[:recheck] }
      end
    end

    def with_other_threads(candidates)
      return candidates unless OTHER_THREAD_MODES.include?(@mode)

      found = OtherThreads.new(@topic).call(candidates.map { |c| c[:commit] },
                                            backports: candidates.to_h { |c| [ c[:commit].id, c[:backports] ] })
      candidates.map { |c| c.merge(other_threads: found.fetch(c[:commit].id, [])) }
    end

    def compact_threads(list)
      list.map { |t| { "topic_id" => t["topic_id"], "verdict" => t.dig("verdict", "verdict"),
                       "source_message_id" => t.dig("verdict", "source_message_id") } }
    end

    def with_reviewers(candidates)
      ids = candidates.flat_map { |c| [ c[:commit], *c[:backports] ].map(&:id) }
      rows_all = CommitPerson.parsed.where(commit_id: ids, role: [ "reviewer", CommitPerson::COMMITTER ])
                             .includes(person: :default_alias).to_a
      Person.preload_public_visibility(rows_all.filter_map(&:person))
      people = rows_all.group_by(&:commit_id)
      candidates.map do |c|
        commits = [ c[:commit], *c[:backports] ]
        rows = commits.flat_map { |commit| people[commit.id] || [] }
        reviewers = rows.select { |r| r.role == "reviewer" }.map { |r| CommitterReviews.name(r) }.compact.uniq
        c.merge(reviewers: reviewers, committer_reviewers: CommitterReviews.names(commits, rows))
      end
    end
  end
end
