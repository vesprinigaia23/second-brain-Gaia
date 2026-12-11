# frozen_string_literal: true

require 'base64'
require 'cgi'
require 'date'
require 'fileutils'
require 'json'
require 'open3'
require 'pathname'
require 'rexml/document'
require 'time'
require 'uri'
require 'yaml'

module SecondBrain
  class VaultError < StandardError
    attr_reader :status

    def initialize(message, status = 400)
      super(message)
      @status = status
    end
  end

  class VaultManager
    FOLDERS = [
      {
        id: '00_Inbox',
        label: 'Inbox',
        subtitle: 'Cattura rapida',
        color: '#f59e0b',
        icon: 'inbox',
        description: 'Punto di arrivo per idee, link, appunti e task da smistare.'
      },
      {
        id: '01_Projects',
        label: 'Projects',
        subtitle: 'Progetti attivi',
        color: '#3b82f6',
        icon: 'rocket',
        description: 'Iniziative con obiettivo misurabile e scadenza.'
      },
      {
        id: '02_Areas',
        label: 'Areas',
        subtitle: 'Aree di vita',
        color: '#10b981',
        icon: 'compass',
        description: 'Responsabilità continue senza data di fine.'
      },
      {
        id: '03_Resources',
        label: 'Resources',
        subtitle: 'Zettelkasten & Risorse',
        color: '#8b5cf6',
        icon: 'book',
        description: 'Note permanenti collegate, concetti e materiali di riferimento.'
      },
      {
        id: '04_Archive',
        label: 'Archive',
        subtitle: 'Archivio',
        color: '#64748b',
        icon: 'archive',
        description: 'Progetti conclusi o elementi non più attivi.'
      },
      {
        id: '05_Daily',
        label: 'Daily Notes',
        subtitle: 'Diario giornaliero',
        color: '#ec4899',
        icon: 'calendar',
        description: 'Note quotidiane con priorità, catture e riflessioni.'
      },
      {
        id: '06_Templates',
        label: 'Templates',
        subtitle: 'Modelli pronti',
        color: '#06b6d4',
        icon: 'layers',
        description: 'Modelli riutilizzabili per creare note coerenti.'
      }
    ].freeze

    FOLDER_MAP = FOLDERS.each_with_object({}) { |f, h| h[f[:id]] = f }.freeze

    attr_reader :vault_dir

    def initialize(vault_dir)
      @vault_dir = File.expand_path(vault_dir)
      ensure_structure!
    end

    def ensure_structure!
      FileUtils.mkdir_p(@vault_dir)
      FOLDERS.each do |folder|
        FileUtils.mkdir_p(File.join(@vault_dir, folder[:id]))
      end
    end

    # Safely resolve a relative path inside the vault directory.
    def resolve_safe_path(rel_path, require_md: true)
      raise VaultError.new('Percorso mancante', 400) if rel_path.nil? || rel_path.to_s.strip.empty?

      clean = rel_path.to_s.dup.force_encoding('UTF-8').tr('\\', '/').strip.sub(%r{^/+}, '')
      raise VaultError.new('Percorso non valido', 400) if clean.include?("\0") || clean.split('/').include?('..')

      clean = "#{clean}.md" if require_md && !clean.downcase.end_with?('.md')
      full = File.expand_path(File.join(@vault_dir, clean))
      vault_prefix = @vault_dir.end_with?('/') ? @vault_dir : "#{@vault_dir}/"
      raise VaultError.new('Accesso fuori dal vault non consentito', 403) unless full.start_with?(vault_prefix)

      [clean, full]
    end

    def sanitize_filename(name)
      cleaned = name.to_s.strip
      cleaned = cleaned.gsub(/[\/\\:*?"<>|]/, ' ').gsub(/\s+/, ' ').strip
      cleaned = 'Nota senza titolo' if cleaned.empty?
      cleaned
    end

    def folder_for_path(rel_path)
      first = rel_path.split('/').first
      FOLDER_MAP.key?(first) ? first : '03_Resources'
    end

    def scan_notes
      notes = []
      Dir.glob(File.join(@vault_dir, '**', '*.md')).sort.each do |full_path|
        next if File.directory?(full_path)

        rel = Pathname.new(full_path).relative_path_from(Pathname.new(@vault_dir)).to_s.tr('\\', '/')
        next if rel.split('/').any? { |seg| seg.start_with?('.') }

        raw = File.read(full_path, encoding: 'UTF-8')
        stat = File.stat(full_path)
        parsed = parse_markdown(raw, rel, stat.mtime)
        notes << parsed
      end

      attach_links!(notes)
      notes
    end

    def list_vault
      notes = scan_notes
      non_template_notes = notes.reject { |n| n[:folder] == '06_Templates' }

      tag_counts = Hash.new(0)
      non_template_notes.each do |n|
        n[:tags].each { |t| tag_counts[t] += 1 }
      end

      folder_counts = Hash.new(0)
      notes.each { |n| folder_counts[n[:folder]] += 1 }

      folders_payload = FOLDERS.map do |f|
        f.merge(count: folder_counts[f[:id]])
      end

      all_tasks = []
      non_template_notes.each do |n|
        n[:tasks].each do |task|
          all_tasks << task.merge(
            note_path: n[:path],
            note_title: n[:title],
            folder: n[:folder]
          )
        end
      end

      templates = notes.select { |n| n[:folder] == '06_Templates' }.map do |t|
        {
          path: t[:path],
          name: File.basename(t[:path], '.md'),
          title: t[:title]
        }
      end

      total_links = non_template_notes.sum { |n| n[:outgoing_links].size }
      open_tasks_count = all_tasks.count { |t| !t[:done] }

      {
        vault_path: @vault_dir,
        folders: folders_payload,
        courses: list_courses,
        notes: notes.map { |n| note_summary(n) }.sort_by { |n| [n[:folder], n[:subpath], n[:title].downcase] },
        recent_notes: non_template_notes.sort_by { |n| -n[:mtime].to_i }.first(8).map { |n| note_summary(n) },
        tags: tag_counts.sort_by { |k, v| [-v, k] }.map { |k, v| { name: k, count: v } },
        templates: templates,
        tasks: all_tasks,
        stats: {
          total_notes: non_template_notes.size,
          inbox_count: folder_counts['00_Inbox'],
          projects_count: folder_counts['01_Projects'],
          total_links: total_links,
          open_tasks: open_tasks_count,
          done_tasks: all_tasks.size - open_tasks_count,
          tags_count: tag_counts.size
        }
      }
    end

    def get_note(rel_path)
      clean, full = resolve_safe_path(rel_path)
      raise VaultError.new("Nota non trovata: #{clean}", 404) unless File.file?(full)

      notes = scan_notes
      found = notes.find { |n| n[:path] == clean }
      raise VaultError.new("Nota non trovata: #{clean}", 404) unless found

      found
    end

    def create_note(folder: '00_Inbox', subfolder: nil, title: nil, content: nil, template: nil, tags: nil, overwrite: false)
      target_folder = FOLDER_MAP.key?(folder.to_s) ? folder.to_s : '00_Inbox'
      sub_segments = subfolder.to_s.split('/').map { |s| sanitize_filename(s) }.reject { |s| s.empty? || s == 'Nota senza titolo' }
      folder_prefix = ([target_folder] + sub_segments).join('/')
      safe_title = sanitize_filename(title || 'Nuova Nota')
      rel_path = "#{folder_prefix}/#{safe_title}.md"
      clean, full = resolve_safe_path(rel_path)

      if File.exist?(full) && !overwrite
        # Append timestamp suffix to avoid accidental overwrite when creating quick notes
        stamp = Time.now.strftime('%H%M%S')
        rel_path = "#{folder_prefix}/#{safe_title} #{stamp}.md"
        clean, full = resolve_safe_path(rel_path)
      end

      now = Time.now
      body = if content && !content.to_s.empty?
               content.to_s
             elsif template && !template.to_s.strip.empty?
               render_template(template, safe_title, now)
             else
               default_note_content(safe_title, target_folder, tags || [], now)
             end

      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, body, encoding: 'UTF-8')
      get_note(clean)
    end

    def list_courses
      uni_dir = File.join(@vault_dir, '02_Areas', 'Università')
      return [] unless Dir.exist?(uni_dir)

      Dir.children(uni_dir)
         .select { |entry| File.directory?(File.join(uni_dir, entry)) && !entry.start_with?('.') && entry != 'allegati' }
         .sort_by(&:downcase)
    end

    def create_course(name:)
      course_name = sanitize_filename(name)
      raise VaultError.new('Inserisci il nome del corso', 400) if course_name == 'Nota senza titolo' && name.to_s.strip.empty?

      course_dir = File.join(@vault_dir, '02_Areas', 'Università', course_name)
      FileUtils.mkdir_p(File.join(course_dir, 'allegati'))

      hub_rel = "02_Areas/Università/#{course_name}/#{course_name}.md"
      _, hub_full = resolve_safe_path(hub_rel)
      unless File.exist?(hub_full)
        content = render_template('Hub Corso', course_name, Time.now)
        File.write(hub_full, content, encoding: 'UTF-8')
      end

      get_note(hub_rel)
    end

    def resolve_asset_path(rel_path)
      clean, full = resolve_safe_path(rel_path, require_md: false)
      raise VaultError.new("File non trovato: #{clean}", 404) unless File.file?(full)

      [clean, full]
    end

    def import_material(course:, filename:, content_base64:, create_lecture_note: true)
      course_name = sanitize_filename(course)
      raise VaultError.new('Specifica il corso di destinazione', 400) if course.to_s.strip.empty?
      raise VaultError.new('Nome file mancante', 400) if filename.to_s.strip.empty?

      raw_bytes = Base64.decode64(content_base64.to_s)
      raise VaultError.new('File vuoto o non valido', 400) if raw_bytes.empty?
      raise VaultError.new('File troppo grande (max 40 MB)', 413) if raw_bytes.bytesize > 40 * 1024 * 1024

      create_course(name: course_name)

      ext = File.extname(filename).downcase
      base_raw = File.basename(filename, ext)
      safe_base = sanitize_filename(base_raw)
      course_sub = "Università/#{course_name}"
      course_tag = course_name.downcase.gsub(/[^a-z0-9\u00C0-\u017F]+/, '-').gsub(/\A-|-\z/, '')
      date_str = Date.today.strftime('%Y-%m-%d')

      if %w[.md .txt].include?(ext)
        text = raw_bytes.force_encoding('UTF-8').encode('UTF-8', invalid: :replace, undef: :replace, replace: '')
        md_content = if text.lstrip.start_with?('---')
                       text
                     else
                       <<~MD
                         ---
                         title: "#{safe_base.gsub('"', '\"')}"
                         type: lecture
                         course: "[[#{course_name}]]"
                         tags: [università, appunti#{course_tag.empty? ? '' : ", #{course_tag}"}]
                         created: "#{date_str}"
                         updated: "#{date_str}"
                         ---

                         # #{safe_base}

                         - **Corso:** [[#{course_name}]]

                         #{text}
                       MD
                     end
        note = create_note(folder: '02_Areas', subfolder: course_sub, title: safe_base, content: md_content)
        return { kind: 'note', note: note, asset_path: nil }
      end

      # Store original binary file in allegati/
      asset_rel = unique_asset_rel("02_Areas/Università/#{course_name}/allegati", "#{safe_base}#{ext}")
      _, asset_full = resolve_safe_path(asset_rel, require_md: false)
      FileUtils.mkdir_p(File.dirname(asset_full))
      File.binwrite(asset_full, raw_bytes)
      asset_url = "/api/asset?path=#{URI.encode_www_form_component(asset_rel)}"

      if %w[.docx .doc .rtf .odt].include?(ext)
        converted_md = convert_word_to_markdown(asset_full)
        note_body = <<~MD
          ---
          title: "#{safe_base.gsub('"', '\"')}"
          type: lecture
          course: "[[#{course_name}]]"
          source_file: "#{asset_rel}"
          tags: [università, appunti, word#{course_tag.empty? ? '' : ", #{course_tag}"}]
          created: "#{date_str}"
          updated: "#{date_str}"
          ---

          # #{safe_base}

          - **Corso:** [[#{course_name}]]
          - **File Word originale:** [📎 #{File.basename(asset_rel)}](#{asset_url})

          ---

          #{converted_md}
        MD
        note = create_note(folder: '02_Areas', subfolder: course_sub, title: safe_base, content: note_body)
        return { kind: 'word_converted', note: note, asset_path: asset_rel }
      end

      # Slides / PDF / Images
      if create_lecture_note
        note_body = <<~MD
          ---
          title: "#{safe_base.gsub('"', '\"')}"
          type: lecture
          course: "[[#{course_name}]]"
          slide_file: "#{asset_rel}"
          tags: [università, slide, moodle#{course_tag.empty? ? '' : ", #{course_tag}"}]
          created: "#{date_str}"
          updated: "#{date_str}"
          ---

          # 📖 #{safe_base}

          - **Corso:** [[#{course_name}]]
          - **Data importazione:** #{date_str}
          - **Slide Moodle:** [📎 Apri #{File.basename(asset_rel)}](#{asset_url})

          ## 🎯 Concetti chiave (Sintesi in 3 righe)
          1. 
          2. 
          3. 

          ## 📝 Appunti integrati (Slide + Word)
          - 

          ## ❓ Dubbi / Domande per il ripasso
          - [ ] 

          ## 🔗 Schede Argomento collegate
          - [[]]
        MD
        note = create_note(folder: '02_Areas', subfolder: course_sub, title: safe_base, content: note_body)
        return { kind: 'slide_linked', note: note, asset_path: asset_rel }
      end

      { kind: 'asset_only', note: nil, asset_path: asset_rel }
    end

    def save_note(path:, content:, new_path: nil, update_links: true)
      clean, full = resolve_safe_path(path)
      raise VaultError.new("Nota non trovata: #{clean}", 404) unless File.file?(full)

      old_note = parse_markdown(File.read(full, encoding: 'UTF-8'), clean, File.mtime(full))
      updated_content = touch_frontmatter_updated(content.to_s, Date.today.strftime('%Y-%m-%d'))

      target_clean = clean
      target_full = full

      if new_path && !new_path.to_s.strip.empty?
        nclean, nfull = resolve_safe_path(new_path)
        if nclean != clean
          raise VaultError.new("Esiste già una nota in #{nclean}", 409) if File.exist?(nfull)

          FileUtils.mkdir_p(File.dirname(nfull))
          FileUtils.mv(full, nfull)
          target_clean = nclean
          target_full = nfull

          if update_links
            old_name = File.basename(clean, '.md')
            new_name = File.basename(nclean, '.md')
            if old_name != new_name
              updated_content = update_title_heading_and_frontmatter(updated_content, old_name, new_name)
              rewrite_incoming_links!(old_name, new_name, exclude_path: target_clean)
            end
          end
        end
      end

      File.write(target_full, updated_content, encoding: 'UTF-8')
      get_note(target_clean)
    end

    def delete_note(path:, archive: false)
      clean, full = resolve_safe_path(path)
      raise VaultError.new("Nota non trovata: #{clean}", 404) unless File.file?(full)

      if archive && !clean.start_with?('04_Archive/')
        base = File.basename(clean)
        dest_rel = "04_Archive/#{base}"
        dclean, dfull = resolve_safe_path(dest_rel)
        if File.exist?(dfull)
          stamp = Time.now.strftime('%Y%m%d-%H%M%S')
          dclean, dfull = resolve_safe_path("04_Archive/#{File.basename(clean, '.md')} (#{stamp}).md")
        end
        FileUtils.mkdir_p(File.dirname(dfull))
        FileUtils.mv(full, dfull)
        return { deleted: false, archived: true, path: dclean }
      end

      File.delete(full)
      { deleted: true, archived: false, path: clean }
    end

    def open_or_create_daily(date_str = nil)
      day = (date_str && !date_str.strip.empty?) ? date_str.strip : Date.today.strftime('%Y-%m-%d')
      raise VaultError.new('Formato data non valido (atteso YYYY-MM-DD)', 400) unless day.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      rel_path = "05_Daily/#{day}.md"
      clean, full = resolve_safe_path(rel_path)

      unless File.exist?(full)
        now = Time.now
        content = render_template('Daily Note', day, now, date_override: day)
        FileUtils.mkdir_p(File.dirname(full))
        File.write(full, content, encoding: 'UTF-8')
      end

      get_note(clean)
    end

    def quick_capture(text:, mode: 'inbox_note', title: nil, tags: [], as_task: false)
      raw_text = text.to_s.strip
      raise VaultError.new('Inserisci un testo da catturare', 400) if raw_text.empty?

      now = Time.now
      date_str = now.strftime('%Y-%m-%d')
      time_str = now.strftime('%H:%M')
      clean_tags = Array(tags).map { |t| t.to_s.strip.delete_prefix('#') }.reject(&:empty?).uniq

      if mode == 'daily_append'
        daily = open_or_create_daily(date_str)
        _, full = resolve_safe_path(daily[:path])
        content = File.read(full, encoding: 'UTF-8')

        prefix = as_task ? '- [ ] ' : '- '
        tag_suffix = clean_tags.empty? ? '' : " #{clean_tags.map { |t| "##{t}" }.join(' ')}"
        entry = "#{prefix}**#{time_str}** — #{raw_text}#{tag_suffix}"

        updated = append_under_heading(content, '## ⚡ Cattura rapida (Inbox)', entry)
        updated = touch_frontmatter_updated(updated, date_str)
        File.write(full, updated, encoding: 'UTF-8')
        return get_note(daily[:path])
      end

      note_title = if title && !title.strip.empty?
                     sanitize_filename(title)
                   else
                     first_line = raw_text.lines.first.to_s.strip.gsub(/[#*\[\]`]/, '')
                     snippet = first_line[0, 48].to_s.strip
                     snippet = "Appunto #{now.strftime('%H-%M-%S')}" if snippet.empty?
                     sanitize_filename(snippet)
                   end

      all_tags = (['inbox'] + clean_tags).uniq
      tag_line = all_tags.join(', ')
      formatted_body = as_task && !raw_text.start_with?('- [') ? "- [ ] #{raw_text}" : raw_text

      content = <<~MD
        ---
        title: "#{note_title.gsub('"', '\"')}"
        type: inbox
        tags: [#{tag_line}]
        created: "#{date_str}"
        updated: "#{date_str}"
        ---

        # #{note_title}

        *Catturato il #{date_str} alle #{time_str}*

        #{formatted_body}
      MD

      create_note(folder: '00_Inbox', title: note_title, content: content, overwrite: false)
    end

    def toggle_task(path:, line_index:)
      clean, full = resolve_safe_path(path)
      raise VaultError.new("Nota non trovata: #{clean}", 404) unless File.file?(full)

      lines = File.read(full, encoding: 'UTF-8').lines
      idx = line_index.to_i
      raise VaultError.new('Indice task non valido', 400) if idx.negative? || idx >= lines.size

      line = lines[idx].chomp
      if line.match?(/\A(\s*[-*]\s+)\[ \](.*)\z/)
        lines[idx] = lines[idx].sub(/\[ \]/, '[x]')
      elsif line.match?(/\A(\s*[-*]\s+)\[[xX]\](.*)\z/)
        lines[idx] = lines[idx].sub(/\[[xX]\]/, '[ ]')
      else
        raise VaultError.new("Nessuna checkbox trovata alla riga #{idx + 1}", 400)
      end

      updated = touch_frontmatter_updated(lines.join, Date.today.strftime('%Y-%m-%d'))
      File.write(full, updated, encoding: 'UTF-8')
      get_note(clean)
    end

    def search(query: '', tag: nil, folder: nil)
      q = query.to_s.strip.downcase
      tag_filter = tag.to_s.strip.delete_prefix('#').downcase
      folder_filter = folder.to_s.strip

      notes = scan_notes
      results = []

      notes.each do |n|
        next if !folder_filter.empty? && n[:folder] != folder_filter
        next if !tag_filter.empty? && n[:tags].none? { |t| t.downcase == tag_filter }

        score = 0
        snippet = n[:excerpt]

        if q.empty?
          score = 1
        else
          title_lc = n[:title].downcase
          content_lc = n[:content].downcase
          tags_lc = n[:tags].map(&:downcase)

          score += 100 if title_lc == q
          score += 50 if title_lc.include?(q)
          score += 30 if tags_lc.any? { |t| t.include?(q) }
          if content_lc.include?(q)
            score += 20
            snippet = extract_match_snippet(n[:content], q)
          end
        end

        next if score.zero?

        results << note_summary(n).merge(score: score, match_snippet: snippet)
      end

      results.sort_by { |r| [-r[:score], r[:title].downcase] }
    end

    def graph_data(center_path: nil, include_ghosts: true, include_templates: false)
      notes = scan_notes
      notes = notes.reject { |n| n[:folder] == '06_Templates' } unless include_templates

      nodes_by_id = {}
      edges = []
      edge_keys = {}

      notes.each do |n|
        folder_info = FOLDER_MAP[n[:folder]] || FOLDER_MAP['03_Resources']
        degree = n[:outgoing_links].size + n[:backlinks].size
        nodes_by_id[n[:path]] = {
          id: n[:path],
          label: n[:title],
          folder: n[:folder],
          folder_label: folder_info[:label],
          color: folder_info[:color],
          tags: n[:tags],
          degree: degree,
          exists: true
        }
      end

      notes.each do |n|
        n[:outgoing_links].each do |link|
          if link[:exists] && nodes_by_id.key?(link[:target_path])
            target_id = link[:target_path]
          elsif include_ghosts
            target_id = "ghost:#{link[:target].downcase}"
            unless nodes_by_id.key?(target_id)
              nodes_by_id[target_id] = {
                id: target_id,
                label: link[:target],
                folder: 'ghost',
                folder_label: 'Da creare',
                color: '#94a3b8',
                tags: [],
                degree: 0,
                exists: false
              }
            end
            nodes_by_id[target_id][:degree] += 1
          else
            next
          end

          next if target_id == n[:path]

          pair = [n[:path], target_id].sort.join('->')
          unless edge_keys.key?(pair)
            edge_keys[pair] = true
            edges << { source: n[:path], target: target_id }
          end
        end
      end

      if center_path && !center_path.to_s.strip.empty?
        center = center_path.to_s.strip
        if nodes_by_id.key?(center)
          connected_ids = { center => true }
          edges.each do |e|
            connected_ids[e[:target]] = true if e[:source] == center
            connected_ids[e[:source]] = true if e[:target] == center
          end
          nodes_by_id.select! { |id, _| connected_ids.key?(id) }
          edges.select! { |e| connected_ids.key?(e[:source]) && connected_ids.key?(e[:target]) }
        end
      end

      {
        nodes: nodes_by_id.values,
        edges: edges
      }
    end

    private

    def note_summary(note)
      {
        path: note[:path],
        filename: File.basename(note[:path], '.md'),
        title: note[:title],
        folder: note[:folder],
        subpath: subpath_for(note[:path]),
        type: note[:type],
        status: note[:status],
        tags: note[:tags],
        excerpt: note[:excerpt],
        outgoing_count: note[:outgoing_links].size,
        backlinks_count: note[:backlinks].size,
        open_tasks: note[:tasks].count { |t| !t[:done] },
        done_tasks: note[:tasks].count { |t| t[:done] },
        updated: note[:updated],
        mtime: note[:mtime].to_i
      }
    end

    def subpath_for(rel_path)
      parts = rel_path.split('/')
      return '' if parts.size <= 2

      parts[1...-1].join('/')
    end

    def unique_asset_rel(dir_rel, filename)
      candidate = "#{dir_rel}/#{filename}"
      _, full = resolve_safe_path(candidate, require_md: false)
      return candidate unless File.exist?(full)

      ext = File.extname(filename)
      base = File.basename(filename, ext)
      "#{dir_rel}/#{base} #{Time.now.strftime('%H%M%S')}#{ext}"
    end

    def convert_word_to_markdown(full_path)
      ext = File.extname(full_path).downcase
      if ext == '.docx'
        md = convert_docx_xml_to_markdown(full_path)
        return md unless md.nil? || md.strip.empty?
      end

      if File.executable?('/usr/bin/textutil')
        stdout, _stderr, status = Open3.capture3('/usr/bin/textutil', '-convert', 'html', '-stdout', full_path)
        return html_to_markdown(stdout) if status.success? && !stdout.strip.empty?

        txt_out, _err2, st2 = Open3.capture3('/usr/bin/textutil', '-convert', 'txt', '-stdout', full_path)
        return txt_out.strip if st2.success? && !txt_out.strip.empty?
      end
      '*Conversione automatica non disponibile: apri il file allegato qui sopra.*'
    end

    def convert_docx_xml_to_markdown(full_path)
      return nil unless File.executable?('/usr/bin/unzip')

      xml_str, _err, status = Open3.capture3('/usr/bin/unzip', '-p', full_path, 'word/document.xml')
      return nil unless status.success? && !xml_str.strip.empty?

      doc = REXML::Document.new(xml_str)
      body = doc.root&.elements['w:body'] || doc.root&.elements['body']
      return nil unless body

      blocks = []
      body.elements.each do |el|
        case el.name
        when 'p'
          line = docx_paragraph_to_md(el)
          blocks << line unless line.nil?
        when 'tbl'
          tbl = docx_table_to_md(el)
          blocks << tbl unless tbl.empty?
        end
      end

      blocks.join("\n\n").gsub(/\n{3,}/, "\n\n").strip
    rescue StandardError
      nil
    end

    def docx_paragraph_to_md(p_el)
      p_pr = p_el.elements['w:pPr'] || p_el.elements['pPr']
      p_style = p_pr ? (p_pr.elements['w:pStyle'] || p_pr.elements['pStyle']) : nil
      style_val = p_style ? (p_style.attributes['w:val'] || p_style.attributes['val'] || '') : ''
      is_list = p_pr ? !(p_pr.elements['w:numPr'] || p_pr.elements['numPr']).nil? : false

      runs = []
      p_el.each_element('.//w:r') do |r_el|
        r_pr = r_el.elements['w:rPr']
        bold = docx_prop_enabled?(r_pr, 'w:b')
        italic = docx_prop_enabled?(r_pr, 'w:i')

        piece = +''
        r_el.elements.each do |child|
          case child.name
          when 't'
            piece << child.text.to_s
          when 'tab'
            piece << ' '
          when 'br'
            piece << "\n"
          end
        end
        next if piece.empty?

        if piece.strip.empty?
          runs << piece
        else
          formatted = piece
          formatted = "**#{formatted.strip}**" if bold && !italic
          formatted = "*#{formatted.strip}*" if italic && !bold
          formatted = "***#{formatted.strip}***" if bold && italic
          leading = piece[/\A\s*/]
          trailing = piece[/\s*\z/]
          runs << "#{leading}#{formatted.strip}#{trailing}" if bold || italic
          runs << piece unless bold || italic
        end
      end

      text = runs.join.gsub(/[ \t]+/, ' ').strip
      return nil if text.empty?

      case style_val
      when /\A(?:Heading|Titolo)\s*1\z/i, /\ATitle\z/i
        "# #{text}"
      when /\A(?:Heading|Titolo)\s*2\z/i, /\ASubtitle\z/i
        "## #{text}"
      when /\A(?:Heading|Titolo)\s*3\z/i
        "### #{text}"
      when /\A(?:Heading|Titolo)\s*4\z/i
        "#### #{text}"
      else
        is_list ? "- #{text}" : text
      end
    end

    def docx_prop_enabled?(r_pr, tag_name)
      return false unless r_pr

      el = r_pr.elements[tag_name]
      return false unless el

      val = el.attributes['w:val'] || el.attributes['val']
      val.nil? || !%w[0 false off].include?(val.to_s.downcase)
    end

    def docx_table_to_md(tbl_el)
      rows = []
      tbl_el.elements.each('w:tr') do |tr|
        cells = []
        tr.elements.each('w:tc') do |tc|
          cell_parts = []
          tc.elements.each('w:p') do |p|
            txt = docx_paragraph_to_md(p)
            cell_parts << txt.sub(/\A#+\s+/, '').sub(/\A-\s+/, '') if txt
          end
          cells << cell_parts.join(' ').gsub('|', '\\|')
        end
        rows << cells unless cells.empty?
      end
      return '' if rows.empty?

      cols = rows.map(&:size).max
      normalized = rows.map { |r| r + Array.new(cols - r.size, '') }
      header = "| #{normalized.first.join(' | ')} |"
      sep = "| #{Array.new(cols, '---').join(' | ')} |"
      body = normalized[1..].map { |r| "| #{r.join(' | ')} |" }
      ([header, sep] + body).join("\n")
    end

    def html_to_markdown(html)
      text = html.dup.force_encoding('UTF-8')
      text.gsub!(/<head\b[^>]*>[\s\S]*?<\/head>/i, '')
      text.gsub!(/<style\b[^>]*>[\s\S]*?<\/style>/i, '')
      text.gsub!(/<script\b[^>]*>[\s\S]*?<\/script>/i, '')

      # Headings
      (1..4).each do |lvl|
        hashes = '#' * lvl
        text.gsub!(/<h#{lvl}\b[^>]*>([\s\S]*?)<\/h#{lvl}>/i) { "\n\n#{hashes} #{strip_inline_html(Regexp.last_match(1)).strip}\n\n" }
      end

      # Lists and paragraphs
      text.gsub!(/<li\b[^>]*>([\s\S]*?)<\/li>/i) { "\n- #{strip_inline_html(Regexp.last_match(1)).strip}" }
      text.gsub!(/<\/?(ul|ol)\b[^>]*>/i, "\n")
      text.gsub!(/<p\b[^>]*>([\s\S]*?)<\/p>/i) do
        inner = strip_inline_html(Regexp.last_match(1)).strip
        inner.empty? ? "\n" : "\n#{inner}\n"
      end
      text.gsub!(/<br\s*\/?>/i, "\n")

      # Strip any remaining tags and clean whitespace
      cleaned = strip_inline_html(text)
      cleaned = CGI.unescapeHTML(cleaned)
      cleaned.gsub(/\r\n?/, "\n").gsub(/\n{3,}/, "\n\n").strip
    end

    def strip_inline_html(fragment)
      out = fragment.dup
      out.gsub!(/<(strong|b)\b[^>]*>([\s\S]*?)<\/\1>/i) do
        inner = Regexp.last_match(2).gsub(/<[^>]+>/, '').strip
        inner.empty? ? '' : "**#{inner}**"
      end
      out.gsub!(/<(em|i)\b[^>]*>([\s\S]*?)<\/\1>/i) do
        inner = Regexp.last_match(2).gsub(/<[^>]+>/, '').strip
        inner.empty? ? '' : "*#{inner}*"
      end
      out.gsub!(/<[^>]+>/, '')
      out.gsub(/[ \t]+\n/, "\n").gsub(/\A[ \t]+/, '')
    end

    def parse_markdown(raw, rel_path, mtime)
      frontmatter, body, fm_end_line = extract_frontmatter(raw)
      folder = folder_for_path(rel_path)
      filename = File.basename(rel_path, '.md')

      # Strip fenced code blocks when scanning metadata
      clean_lines = []
      in_fence = false
      raw.lines.each_with_index do |line, idx|
        if line.lstrip.start_with?('```')
          in_fence = !in_fence
          clean_lines << [idx, '']
          next
        end
        clean_lines << [idx, in_fence ? '' : line]
      end

      headings = []
      tasks = []
      inline_tags = []
      raw_links = []

      clean_lines.each do |idx, line|
        next if idx < fm_end_line

        if (m = line.match(/\A\s*(\#{1,4})\s+(.+?)\s*\z/))
          headings << { level: m[1].length, text: m[2].gsub(/[*_`]/, '').strip, line: idx }
        end

        if (m = line.match(/\A\s*[-*]\s+\[([ xX])\]\s+(.+?)\s*\z/))
          tasks << { line: idx, done: m[1].downcase == 'x', text: m[2].strip }
        end

        line_no_code = line.gsub(/`[^`\n]+`/, '')

        line_no_code.scan(/(?<![A-Za-z0-9_\/#\[])#([A-Za-z0-9_\-\u00C0-\u017F]+)/) do |match|
          inline_tags << match[0]
        end

        line_no_code.scan(/\[\[([^\[\]\n]+)\]\]/) do |match|
          inner = match[0].strip
          next if inner.empty?

          target, alias_text = inner.split('|', 2).map { |s| s&.strip }
          next if target.nil? || target.empty?

          raw_links << {
            target: target,
            alias: alias_text || target,
            line: idx,
            context: line.strip[0, 140]
          }
        end
      end

      fm_tags = Array(frontmatter['tags']).map { |t| t.to_s.strip.delete_prefix('#') }.reject(&:empty?)
      all_tags = (fm_tags + inline_tags).uniq

      title = frontmatter['title'].to_s.strip
      if title.empty?
        first_h1 = headings.find { |h| h[:level] == 1 }
        title = first_h1 ? first_h1[:text] : filename
      end

      excerpt = build_excerpt(body)

      {
        path: rel_path,
        filename: filename,
        folder: folder,
        title: title,
        type: frontmatter['type']&.to_s,
        status: frontmatter['status']&.to_s,
        frontmatter: frontmatter,
        tags: all_tags,
        headings: headings,
        tasks: tasks,
        raw_links: raw_links,
        outgoing_links: [],
        backlinks: [],
        content: raw,
        body: body,
        excerpt: excerpt,
        updated: frontmatter['updated']&.to_s || mtime.strftime('%Y-%m-%d'),
        mtime: mtime
      }
    end

    def extract_frontmatter(raw)
      lines = raw.lines
      return [{}, raw, 0] unless lines.first&.strip == '---'

      end_idx = nil
      lines[1..].each_with_index do |line, offset|
        if line.strip == '---'
          end_idx = offset + 1
          break
        end
      end
      return [{}, raw, 0] unless end_idx

      yaml_str = lines[1...end_idx].join
      data = {}
      begin
        loaded = YAML.safe_load(yaml_str, permitted_classes: [Date, Time], aliases: false)
        data = loaded.is_a?(Hash) ? loaded.transform_keys(&:to_s) : {}
      rescue StandardError
        data = {}
      end

      body = lines[(end_idx + 1)..]&.join.to_s
      [data, body, end_idx + 1]
    end

    def attach_links!(notes)
      lookup = {}
      notes.each do |n|
        lookup[n[:path].downcase] = n
        lookup[n[:path].sub(/\.md\z/i, '').downcase] = n
        lookup[n[:filename].downcase] ||= n
        lookup[n[:title].downcase] ||= n
      end

      notes.each do |n|
        seen_targets = {}
        n[:raw_links].each do |rl|
          key = rl[:target].sub(/\.md\z/i, '').downcase
          target_note = lookup[key]

          out_item = {
            target: rl[:target],
            alias: rl[:alias],
            exists: !target_note.nil?,
            target_path: target_note ? target_note[:path] : nil,
            target_title: target_note ? target_note[:title] : rl[:target],
            line: rl[:line]
          }
          dedup_key = out_item[:target_path] || "ghost:#{key}"
          unless seen_targets[dedup_key]
            seen_targets[dedup_key] = true
            n[:outgoing_links] << out_item
          end

          next unless target_note && target_note[:path] != n[:path]

          unless target_note[:backlinks].any? { |b| b[:source_path] == n[:path] && b[:line] == rl[:line] }
            target_note[:backlinks] << {
              source_path: n[:path],
              source_title: n[:title],
              source_folder: n[:folder],
              line: rl[:line],
              context: rl[:context]
            }
          end
        end
        n.delete(:raw_links)
      end
    end

    def build_excerpt(body)
      plain = body.gsub(/```[\s\S]*?```/, ' ')
                  .gsub(/^#+\s+.*$/, '')
                  .gsub(/\[\[([^\]|]+)\|?([^\]]*)\]\]/) { Regexp.last_match(2).empty? ? Regexp.last_match(1) : Regexp.last_match(2) }
                  .gsub(/[*_`>]/, '')
                  .gsub(/\s+/, ' ')
                  .strip
      plain[0, 150].to_s
    end

    def extract_match_snippet(content, query_lc)
      lines = content.lines
      matched = lines.find { |l| l.downcase.include?(query_lc) }
      return '' unless matched

      matched.strip[0, 160].to_s
    end

    def render_template(template_name, title, now, date_override: nil)
      date_str = date_override || now.strftime('%Y-%m-%d')
      time_str = now.strftime('%H:%M')
      datetime_str = "#{date_str} #{time_str}"

      candidate_rel = template_name.include?('/') ? template_name : "06_Templates/#{template_name}"
      _, full = resolve_safe_path(candidate_rel)

      raw = if File.file?(full)
              File.read(full, encoding: 'UTF-8')
            else
              default_note_content(title, '03_Resources', [], now)
            end

      raw.gsub('{{title}}', title)
         .gsub('{{date}}', date_str)
         .gsub('{{time}}', time_str)
         .gsub('{{datetime}}', datetime_str)
    end

    def default_note_content(title, folder, tags, now)
      date_str = now.strftime('%Y-%m-%d')
      type_by_folder = {
        '00_Inbox' => 'inbox',
        '01_Projects' => 'project',
        '02_Areas' => 'area',
        '03_Resources' => 'permanent',
        '04_Archive' => 'archive',
        '05_Daily' => 'daily',
        '06_Templates' => 'template'
      }
      note_type = type_by_folder[folder] || 'note'
      tag_list = ([note_type] + Array(tags).map { |t| t.to_s.strip.delete_prefix('#') }).reject(&:empty?).uniq

      <<~MD
        ---
        title: "#{title.gsub('"', '\"')}"
        type: #{note_type}
        tags: [#{tag_list.join(', ')}]
        created: "#{date_str}"
        updated: "#{date_str}"
        ---

        # #{title}

        Scrivi qui i tuoi appunti e collega altri concetti con `[[Nome Nota]]`.
      MD
    end

    def touch_frontmatter_updated(content, date_str)
      lines = content.lines
      return content unless lines.first&.strip == '---'

      end_idx = nil
      lines[1..].each_with_index do |line, offset|
        if line.strip == '---'
          end_idx = offset + 1
          break
        end
      end
      return content unless end_idx

      updated_found = false
      (1...end_idx).each do |i|
        if lines[i].match?(/\Aupdated\s*:/)
          lines[i] = "updated: \"#{date_str}\"\n"
          updated_found = true
          break
        end
      end

      lines.insert(end_idx, "updated: \"#{date_str}\"\n") unless updated_found
      lines.join
    end

    def update_title_heading_and_frontmatter(content, old_name, new_name)
      out = content.sub(/\A(---\s*\n[\s\S]*?^title:\s*)["']?#{Regexp.escape(old_name)}["']?(\s*\n)/m, "\\1\"#{new_name}\"\\2")
      out.sub(/^#\s+#{Regexp.escape(old_name)}\s*$/, "# #{new_name}")
    end

    def rewrite_incoming_links!(old_name, new_name, exclude_path: nil)
      pattern = /\[\[#{Regexp.escape(old_name)}(\|[^\]]+)?\]\]/i
      Dir.glob(File.join(@vault_dir, '**', '*.md')).each do |full_path|
        rel = Pathname.new(full_path).relative_path_from(Pathname.new(@vault_dir)).to_s.tr('\\', '/')
        next if rel == exclude_path

        raw = File.read(full_path, encoding: 'UTF-8')
        next unless raw.match?(pattern)

        updated = raw.gsub(pattern) do
          alias_part = Regexp.last_match(1) || ''
          "[[#{new_name}#{alias_part}]]"
        end
        File.write(full_path, updated, encoding: 'UTF-8')
      end
    end

    def append_under_heading(content, heading, entry)
      lines = content.lines
      idx = lines.index { |l| l.strip.casecmp?(heading.strip) }

      if idx
        insert_at = idx + 1
        while insert_at < lines.size && !lines[insert_at].lstrip.start_with?('## ')
          insert_at += 1
        end
        # Remove trailing empty placeholder "- " right under the heading if present
        if insert_at > idx + 1 && lines[insert_at - 1].strip == '-'
          lines[insert_at - 1] = "#{entry}\n"
        else
          prefix = (insert_at > 0 && !lines[insert_at - 1].end_with?("\n")) ? "\n" : ''
          lines.insert(insert_at, "#{prefix}#{entry}\n")
        end
        lines.join
      else
        sep = content.end_with?("\n") ? '' : "\n"
        "#{content}#{sep}\n#{heading}\n#{entry}\n"
      end
    end
  end
end
