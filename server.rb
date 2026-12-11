#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'uri'
require 'webrick'
require_relative 'lib/vault'

module SecondBrain
  class ServerApp
    MIME_TYPES = {
      '.html' => 'text/html; charset=utf-8',
      '.css' => 'text/css; charset=utf-8',
      '.js' => 'application/javascript; charset=utf-8',
      '.json' => 'application/json; charset=utf-8',
      '.svg' => 'image/svg+xml',
      '.png' => 'image/png',
      '.jpg' => 'image/jpeg',
      '.jpeg' => 'image/jpeg',
      '.pdf' => 'application/pdf',
      '.pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      '.ppt' => 'application/vnd.ms-powerpoint',
      '.docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      '.doc' => 'application/msword',
      '.rtf' => 'application/rtf',
      '.ico' => 'image/x-icon'
    }.freeze

    def initialize(root_dir:, port: 4321, bind_address: '127.0.0.1')
      @root_dir = File.expand_path(root_dir)
      @public_dir = File.join(@root_dir, 'public')
      @vault = VaultManager.new(File.join(@root_dir, 'vault'))
      @port = port.to_i
      @bind_address = bind_address
    end

    def build_server
      server = WEBrick::HTTPServer.new(
        BindAddress: @bind_address,
        Port: @port,
        Logger: WEBrick::Log.new($stderr, WEBrick::Log::WARN),
        AccessLog: []
      )

      server.mount_proc('/') do |req, res|
        handle_request(req, res)
      end

      server
    end

    def handle_request(req, res)
      path = req.path
      if path.start_with?('/api/')
        handle_api(req, res)
      else
        serve_static(path, res)
      end
    rescue VaultError => e
      json_response(res, e.status, { error: e.message })
    rescue JSON::ParserError
      json_response(res, 400, { error: 'Payload JSON non valido' })
    rescue StandardError => e
      warn("[SecondBrain] #{e.class}: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
      json_response(res, 500, { error: "Errore interno: #{e.message}" })
    end

    private

    def handle_api(req, res)
      method = req.request_method
      path = req.path
      query = {}
      (req.query || {}).each do |k, v|
        query[k.to_s.dup.force_encoding('UTF-8')] = v.to_s.dup.force_encoding('UTF-8')
      end

      case [method, path]
      when ['GET', '/api/health']
        json_response(res, 200, { ok: true, vault_dir: @vault.vault_dir, time: Time.now.iso8601 })
      when ['GET', '/api/vault']
        json_response(res, 200, @vault.list_vault)
      when ['GET', '/api/note']
        note = @vault.get_note(query['path'])
        json_response(res, 200, { note: note })
      when ['POST', '/api/note']
        body = parse_json_body(req)
        note = @vault.create_note(
          folder: body['folder'] || '00_Inbox',
          subfolder: body['subfolder'],
          title: body['title'],
          content: body['content'],
          template: body['template'],
          tags: body['tags'],
          overwrite: body['overwrite'] == true
        )
        json_response(res, 201, { note: note })
      when ['POST', '/api/courses']
        body = parse_json_body(req)
        note = @vault.create_course(name: body['name'])
        json_response(res, 201, { note: note })
      when ['POST', '/api/import']
        body = parse_json_body(req)
        result = @vault.import_material(
          course: body['course'],
          filename: body['filename'],
          content_base64: body['content_base64'],
          create_lecture_note: body.key?('create_lecture_note') ? body['create_lecture_note'] : true
        )
        json_response(res, 201, result)
      when ['GET', '/api/asset']
        _, full = @vault.resolve_asset_path(query['path'])
        ext = File.extname(full).downcase
        res.status = 200
        res['Content-Type'] = MIME_TYPES[ext] || 'application/octet-stream'
        res['Content-Disposition'] = "inline; filename=\"#{File.basename(full).gsub('"', '')}\""
        res['Cache-Control'] = 'no-store'
        res.body = File.binread(full)
      when ['PUT', '/api/note']
        body = parse_json_body(req)
        note = @vault.save_note(
          path: body['path'],
          content: body['content'],
          new_path: body['new_path'],
          update_links: body.key?('update_links') ? body['update_links'] : true
        )
        json_response(res, 200, { note: note })
      when ['DELETE', '/api/note']
        archive = query['archive'] == 'true'
        result = @vault.delete_note(path: query['path'], archive: archive)
        json_response(res, 200, result)
      when ['POST', '/api/inbox']
        body = parse_json_body(req)
        note = @vault.quick_capture(
          text: body['text'],
          mode: body['mode'] || 'inbox_note',
          title: body['title'],
          tags: body['tags'] || [],
          as_task: body['as_task'] == true
        )
        json_response(res, 201, { note: note })
      when ['POST', '/api/daily']
        body = parse_json_body(req)
        note = @vault.open_or_create_daily(body['date'])
        json_response(res, 200, { note: note })
      when ['POST', '/api/note/toggle-task']
        body = parse_json_body(req)
        note = @vault.toggle_task(path: body['path'], line_index: body['line_index'])
        json_response(res, 200, { note: note })
      when ['GET', '/api/search']
        results = @vault.search(query: query['q'], tag: query['tag'], folder: query['folder'])
        json_response(res, 200, { results: results })
      when ['GET', '/api/graph']
        data = @vault.graph_data(
          center_path: query['center'],
          include_ghosts: query['ghosts'] != 'false',
          include_templates: query['templates'] == 'true'
        )
        json_response(res, 200, data)
      else
        json_response(res, 404, { error: "Endpoint non trovato: #{method} #{path}" })
      end
    end

    def serve_static(req_path, res)
      clean = req_path == '/' ? 'index.html' : req_path.sub(%r{^/+}, '')
      clean = 'index.html' if clean.empty?
      raise VaultError.new('Percorso non valido', 400) if clean.include?('..') || clean.include?("\0")

      full = File.expand_path(File.join(@public_dir, clean))
      pub_prefix = @public_dir.end_with?('/') ? @public_dir : "#{@public_dir}/"
      raise VaultError.new('Accesso negato', 403) unless full.start_with?(pub_prefix)

      full = File.join(@public_dir, 'index.html') unless File.file?(full)
      ext = File.extname(full).downcase
      res.status = 200
      res['Content-Type'] = MIME_TYPES[ext] || 'application/octet-stream'
      res['Cache-Control'] = 'no-store'
      res.body = File.binread(full)
    end

    def parse_json_body(req)
      raw = req.body.to_s.force_encoding('UTF-8').strip
      return {} if raw.empty?

      JSON.parse(raw)
    end

    def json_response(res, status, payload)
      res.status = status
      res['Content-Type'] = 'application/json; charset=utf-8'
      res['Cache-Control'] = 'no-store'
      res.body = JSON.generate(payload)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  port = (ENV['PORT'] || ARGV[0] || 4321).to_i
  host = ENV['HOST'] || '127.0.0.1'
  app = SecondBrain::ServerApp.new(root_dir: __dir__, port: port, bind_address: host)
  server = app.build_server

  trap('INT') { server.shutdown }
  trap('TERM') { server.shutdown }

  puts "Second Brain avviato su http://#{host}:#{port}"
  puts "Vault Markdown: #{File.join(__dir__, 'vault')}"
  $stdout.flush
  server.start
end
