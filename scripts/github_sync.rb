#!/usr/bin/env ruby
# frozen_string_literal: true

require 'base64'
require 'json'
require 'net/http'
require 'openssl'
require 'optparse'
require 'pathname'
require 'time'
require 'uri'

module SecondBrain
  class GitHubSync
    API_BASE = 'https://api.github.com'
    EXECUTABLE_FILES = %w[start.sh server.rb scripts/github_sync.rb].freeze
    PUBLIC_EXCLUDED_FILES = [
      'GEMINI.md',
      'vault/03_Resources/Prompt & Workflow — Ricerca Giuridica IT e UE.md',
      'vault/06_Templates/Scheda Ricerca Normativa (IT-UE).md'
    ].freeze

    def initialize(root_dir:, repo:, message:, dry_run: false, public_template: false, reset_history: false, make_public: false)
      @root_dir = File.expand_path(root_dir)
      @repo = repo
      @message = message
      @dry_run = dry_run
      @public_template = public_template
      @reset_history = reset_history
      @make_public = make_public
    end

    def collect_files
      root_pn = Pathname.new(@root_dir)
      files = []

      Dir.glob(File.join(@root_dir, '**', '*'), File::FNM_DOTMATCH).sort.each do |full|
        next if File.directory?(full)

        rel = Pathname.new(full).relative_path_from(root_pn).to_s.tr('\\', '/')
        next if excluded?(rel)

        mode = (EXECUTABLE_FILES.include?(rel) || File.executable?(full)) ? '100755' : '100644'
        size = File.size(full)
        files << { rel: rel, full: full, mode: mode, size: size }
      end

      files
    end

    def run
      files = collect_files
      total_bytes = files.sum { |f| f[:size] }
      total_mb = (total_bytes / (1024.0 * 1024.0)).round(2)

      if @dry_run
        puts "DRY RUN — Cartella: #{@root_dir}"
        puts "Repository target: #{@repo} (public_template=#{@public_template}, reset_history=#{@reset_history}, make_public=#{@make_public})"
        puts "File da caricare (#{files.size}, #{total_mb} MB):"
        files.each do |f|
          kb = (f[:size] / 1024.0).round(1)
          puts "  [#{f[:mode]}] #{f[:rel]} (#{kb} KB)"
        end
        return
      end

      token = load_token!
      @token = token

      user = api_json(:get, '/user')
      login = user.fetch('login')
      puts "Autenticato su GitHub come: #{login}"

      repo_info, branch = ensure_repo!(login)
      puts "Repository pronto: #{repo_info['html_url']} (privato: #{repo_info['private']}, branch: #{branch})"

      head_sha = @reset_history ? nil : fetch_head_sha(login, branch)

      puts "Caricamento di #{files.size} file (#{total_mb} MB)..."
      tree_entries = []
      files.each_with_index do |f, idx|
        content_b64 = Base64.strict_encode64(File.binread(f[:full]))
        blob = api_json(:post, "/repos/#{login}/#{@repo}/git/blobs", {
          content: content_b64,
          encoding: 'base64'
        })
        tree_entries << {
          path: f[:rel],
          mode: f[:mode],
          type: 'blob',
          sha: blob.fetch('sha')
        }
        if ((idx + 1) % 10).zero? || idx + 1 == files.size
          puts "  Caricati #{idx + 1}/#{files.size} file..."
          $stdout.flush
        end
      end

      tree = api_json(:post, "/repos/#{login}/#{@repo}/git/trees", { tree: tree_entries })
      commit_payload = {
        message: @message,
        tree: tree.fetch('sha'),
        parents: head_sha ? [head_sha] : []
      }
      commit = api_json(:post, "/repos/#{login}/#{@repo}/git/commits", commit_payload)
      commit_sha = commit.fetch('sha')

      if @reset_history
        status, = api_request(:get, "/repos/#{login}/#{@repo}/git/refs/heads/#{branch}")
        if status == 200
          api_json(:patch, "/repos/#{login}/#{@repo}/git/refs/heads/#{branch}", { sha: commit_sha, force: true })
        else
          api_json(:post, "/repos/#{login}/#{@repo}/git/refs", { ref: "refs/heads/#{branch}", sha: commit_sha })
        end
      elsif head_sha
        api_json(:patch, "/repos/#{login}/#{@repo}/git/refs/heads/#{branch}", { sha: commit_sha })
      else
        api_json(:post, "/repos/#{login}/#{@repo}/git/refs", {
          ref: "refs/heads/#{branch}",
          sha: commit_sha
        })
      end

      final_private = repo_info['private']
      if @make_public
        updated_repo = api_json(:patch, "/repos/#{login}/#{@repo}", { private: false })
        final_private = updated_repo['private']
        puts "Visibilità aggiornata: private=#{final_private}"
      end

      puts "\nSincronizzazione completata!"
      puts "URL: #{repo_info['html_url']}"
      puts "Privato: #{final_private}"
      puts "Branch: #{branch}"
      puts "Commit: #{commit_sha}"
      puts "File caricati: #{files.size} (#{total_mb} MB)"
    end

    private

    def excluded?(rel)
      segments = rel.split('/')
      base = segments.last
      return true if segments.include?('.git')
      return true if base == '.' || base == '..'
      return true if base == '.DS_Store' || base.start_with?('._')
      return true if base == '.github_token'
      return true if base == '.env' || base.start_with?('.env.')
      return true if base.end_with?('.log', '.tmp', '.swp')
      return true if segments.include?('.obsidian') && base.start_with?('workspace') && base.end_with?('.json')

      if @public_template
        return true if rel.start_with?('vault/02_Areas/Università/')
        return true if segments.include?('allegati')
        return true if segments.include?('.agents')
        return true if PUBLIC_EXCLUDED_FILES.include?(rel)
        return true if rel.start_with?('vault/05_Daily/') && rel != 'vault/05_Daily/2026-12-10.md'
      end

      false
    end

    def load_token!
      env_tok = ENV['GITHUB_TOKEN'].to_s.strip
      return env_tok unless env_tok.empty?

      tok_file = File.join(@root_dir, '.github_token')
      if File.file?(tok_file)
        file_tok = File.read(tok_file, encoding: 'UTF-8').strip
        return file_tok unless file_tok.empty?
      end

      abort("Errore: token GitHub mancante. Imposta GITHUB_TOKEN oppure salva il token in #{tok_file}")
    end

    def ensure_repo!(login)
      status, data = api_request(:get, "/repos/#{login}/#{@repo}")
      if status == 404
        puts "Creazione repository '#{@repo}'..."
        created = api_json(:post, '/user/repos', {
          name: @repo,
          private: true,
          auto_init: true,
          description: 'Second Brain — PARA + Zettelkasten'
        })
        branch = created['default_branch'] || 'main'
        5.times do
          st, = api_request(:get, "/repos/#{login}/#{@repo}/git/ref/heads/#{branch}")
          return [created, branch] if st == 200

          sleep 1
        end
        return [created, branch]
      end

      raise "Errore verifica repository (#{status}): #{data.inspect}" unless status == 200

      [data, data['default_branch'] || 'main']
    end

    def fetch_head_sha(login, branch)
      status, data = api_request(:get, "/repos/#{login}/#{@repo}/git/ref/heads/#{branch}")
      return data.dig('object', 'sha') if status == 200

      if status == 409 || status == 404
        put_status, put_data = api_request(:put, "/repos/#{login}/#{@repo}/contents/README.md", {
          message: 'Initialize repository',
          content: Base64.strict_encode64("# Second Brain\n")
        })
        return put_data.dig('commit', 'sha') if [200, 201].include?(put_status)
      end

      nil
    end

    def api_json(method, path, payload = nil)
      status, data = api_request(method, path, payload)
      unless (200..299).include?(status)
        msg = data.is_a?(Hash) ? (data['message'] || data.inspect) : data.to_s
        raise "Errore GitHub API #{method.upcase} #{path} (#{status}): #{msg}"
      end
      data
    end

    def api_request(method, path, payload = nil)
      uri = URI("#{API_BASE}#{path}")
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.read_timeout = 60
      http.open_timeout = 20

      klass = case method
              when :get then Net::HTTP::Get
              when :post then Net::HTTP::Post
              when :put then Net::HTTP::Put
              when :patch then Net::HTTP::Patch
              else raise ArgumentError, "Metodo HTTP non supportato: #{method}"
              end

      req = klass.new(uri.request_uri)
      req['Authorization'] = "Bearer #{@token}"
      req['Accept'] = 'application/vnd.github+json'
      req['X-GitHub-Api-Version'] = '2022-11-28'
      req['User-Agent'] = 'SecondBrain-Sync'
      if payload
        req['Content-Type'] = 'application/json'
        req.body = JSON.generate(payload)
      end

      res = http.request(req)
      parsed = begin
        res.body && !res.body.empty? ? JSON.parse(res.body) : {}
      rescue JSON::ParserError
        res.body
      end
      [res.code.to_i, parsed]
    end
  end
end

if $PROGRAM_NAME == __FILE__
  default_root = File.expand_path('..', __dir__)
  options = {
    root: default_root,
    repo: 'second-brain',
    message: "Sync Second Brain (#{Time.now.strftime('%Y-%m-%d %H:%M')})",
    dry_run: false,
    public_template: false,
    reset_history: false,
    make_public: false
  }

  OptionParser.new do |opts|
    opts.banner = 'Uso: ruby scripts/github_sync.rb [opzioni]'
    opts.on('--repo NAME', 'Nome repository GitHub (default: second-brain)') { |v| options[:repo] = v }
    opts.on('--message MSG', 'Messaggio commit') { |v| options[:message] = v }
    opts.on('--root DIR', 'Directory root del progetto') { |v| options[:root] = v }
    opts.on('--dry-run', 'Simula senza chiamare GitHub') { options[:dry_run] = true }
    opts.on('--public-template', 'Esclude appunti IED, allegati binari e file personali') { options[:public_template] = true }
    opts.on('--reset-history', 'Sostituisce la cronologia del branch con un singolo commit pulito') { options[:reset_history] = true }
    opts.on('--make-public', 'Imposta il repository come pubblico dopo il push') { options[:make_public] = true }
  end.parse!

  SecondBrain::GitHubSync.new(
    root_dir: options[:root],
    repo: options[:repo],
    message: options[:message],
    dry_run: options[:dry_run],
    public_template: options[:public_template],
    reset_history: options[:reset_history],
    make_public: options[:make_public]
  ).run
end
