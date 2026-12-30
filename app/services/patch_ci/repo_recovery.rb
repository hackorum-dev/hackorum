module PatchCi
  # Removes stale git lock files and leftover temporary pack files under the
  # exclusive orchestrator advisory lock (at startup and after any killed git
  # command). Never called from GitRepo#run itself so multi-worker runs cannot
  # delete another worker's active files.
  module RepoRecovery
    module_function

    def git_dir_for(path)
      return nil if path.blank?

      dot_git = File.join(path, ".git")
      if File.directory?(dot_git)
        dot_git
      elsif File.file?(dot_git)
        line = File.read(dot_git, 4096).lines.first.to_s.strip
        return nil unless line.start_with?("gitdir:")
        target = line.delete_prefix("gitdir:").strip
        File.expand_path(target, path)
      elsif File.file?(File.join(path, "HEAD")) && File.directory?(File.join(path, "objects"))
        path.to_s
      end
    rescue SystemCallError
      nil
    end

    def clean!(repo_dir:, worktree_dir: nil)
      removed = []
      if (main_git = git_dir_for(repo_dir))
        removed.concat(remove_locks(main_git))
        removed.concat(remove_temp_packs(main_git))
      end

      if (wt_git = git_dir_for(worktree_dir)) && wt_git != main_git
        removed.concat(remove_locks(wt_git))
      end

      removed
    end

    def remove_locks(git_dir)
      patterns = [
        File.join(git_dir, "*.lock"),
        File.join(git_dir, "refs", "**", "*.lock"),
        File.join(git_dir, "logs", "**", "*.lock")
      ]
      unlink_matches(patterns)
    end

    def remove_temp_packs(git_dir)
      patterns = [
        File.join(git_dir, "objects", "pack", "tmp_pack_*"),
        File.join(git_dir, "objects", "pack", "tmp_idx_*")
      ]
      unlink_matches(patterns)
    end

    def unlink_matches(patterns)
      removed = []
      patterns.each do |pattern|
        Dir.glob(pattern).each do |path|
          next unless File.file?(path) || File.symlink?(path)
          File.unlink(path)
          removed << path
        rescue Errno::ENOENT, SystemCallError
          nil
        end
      end
      removed
    end
  end
end
