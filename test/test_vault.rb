# frozen_string_literal: true

require 'base64'
require 'json'
require 'minitest/autorun'
require 'net/http'
require 'open3'
require 'tmpdir'
require_relative '../lib/vault'
require_relative '../server'

class VaultManagerTest < Minitest::Test
  def setup
    @tmp_dir = Dir.mktmpdir('second_brain_test')
    @vault_dir = File.join(@tmp_dir, 'vault')
    @vault = SecondBrain::VaultManager.new(@vault_dir)

    # Seed template
    tpl_path = File.join(@vault_dir, '06_Templates', 'Daily Note.md')
    File.write(tpl_path, <<~MD)
      ---
      title: "{{title}}"
      type: daily
      tags: [daily]
      created: "{{date}}"
      updated: "{{date}}"
      ---

      # {{date}} — Daily Note

      ## ⚡ Cattura rapida (Inbox)
      - 
    MD
  end

  def teardown
    FileUtils.rm_rf(@tmp_dir)
  end

  def test_creates_para_folder_structure
    %w[00_Inbox 01_Projects 02_Areas 03_Resources 04_Archive 05_Daily 06_Templates].each do |dir|
      assert Dir.exist?(File.join(@vault_dir, dir)), "Expected folder #{dir} to exist"
    end
  end

  def test_rejects_path_traversal
    err = assert_raises(SecondBrain::VaultError) do
      @vault.resolve_safe_path('../../etc/passwd')
    end
    assert_equal 400, err.status
  end

  def test_create_link_backlink_and_rename_updates_links
    target = @vault.create_note(
      folder: '03_Resources',
      title: 'Concetto Base',
      content: "---\ntitle: \"Concetto Base\"\ntags: [zettelkasten]\n---\n\n# Concetto Base\n\nIdea atomica.\n"
    )
    source = @vault.create_note(
      folder: '01_Projects',
      title: 'Progetto Alpha',
      content: "---\ntitle: \"Progetto Alpha\"\ntags: [project]\n---\n\nCollegato a [[Concetto Base]] e [[Nota Mancante]].\n- [ ] Azione uno\n"
    )

    loaded_target = @vault.get_note(target[:path])
    assert_equal 1, loaded_target[:backlinks].size
    assert_equal 'Progetto Alpha', loaded_target[:backlinks].first[:source_title]

    loaded_source = @vault.get_note(source[:path])
    assert_equal 2, loaded_source[:outgoing_links].size
    assert loaded_source[:outgoing_links].any? { |l| l[:exists] && l[:target_path] == target[:path] }
    assert loaded_source[:outgoing_links].any? { |l| !l[:exists] && l[:target] == 'Nota Mancante' }

    # Inline code examples should not create links or tags
    code_note = @vault.create_note(
      folder: '03_Resources',
      title: 'Code Note',
      content: "---\ntitle: \"Code Note\"\ntags: [dev]\n---\n\nUsa `[[EsempioIgnorato]]` e `#tagignorato` nel codice.\n"
    )
    reloaded_code = @vault.get_note(code_note[:path])
    assert_empty reloaded_code[:outgoing_links]
    assert_equal ['dev'], reloaded_code[:tags]

    # Rename target and verify incoming link is rewritten
    renamed = @vault.save_note(
      path: target[:path],
      content: loaded_target[:content],
      new_path: '03_Resources/Concetto Evoluto.md'
    )
    assert_equal '03_Resources/Concetto Evoluto.md', renamed[:path]
    reloaded_source = @vault.get_note(source[:path])
    assert_includes reloaded_source[:content], '[[Concetto Evoluto]]'
    refute_includes reloaded_source[:content], '[[Concetto Base]]'
  end

  def test_daily_note_quick_capture_and_task_toggle
    daily = @vault.open_or_create_daily('2026-12-10')
    assert_equal '05_Daily/2026-12-10.md', daily[:path]

    captured_inbox = @vault.quick_capture(
      text: 'Studiare [[Concetto Evoluto]]',
      mode: 'inbox_note',
      title: 'Idea Veloce',
      tags: ['reading'],
      as_task: true
    )
    assert_equal '00_Inbox/Idea Veloce.md', captured_inbox[:path]
    assert_equal 1, captured_inbox[:tasks].size
    refute captured_inbox[:tasks].first[:done]

    toggled = @vault.toggle_task(path: captured_inbox[:path], line_index: captured_inbox[:tasks].first[:line])
    assert toggled[:tasks].first[:done]

    results = @vault.search(query: 'Studiare', tag: 'reading')
    assert_equal 1, results.size
    assert_equal captured_inbox[:path], results.first[:path]
  end

  def test_graph_and_archive
    @vault.create_note(folder: '03_Resources', title: 'A', content: "# A\nLink a [[B]].\n")
    @vault.create_note(folder: '03_Resources', title: 'B', content: "# B\nLink a [[C]].\n")

    graph = @vault.graph_data(include_ghosts: true)
    assert_equal 3, graph[:nodes].size
    assert_equal 2, graph[:edges].size
    assert graph[:nodes].any? { |n| !n[:exists] && n[:label] == 'C' }

    res = @vault.delete_note(path: '03_Resources/B.md', archive: true)
    assert res[:archived]
    assert File.exist?(File.join(@vault_dir, '04_Archive', 'B.md'))
  end

  def test_course_creation_word_and_slide_import
    hub = @vault.create_course(name: 'Analisi 1')
    assert_equal '02_Areas/Università/Analisi 1/Analisi 1.md', hub[:path]
    assert_includes @vault.list_courses, 'Analisi 1'

    # Generate a real minimal .docx (ZIP containing word/document.xml)
    docx_stage = File.join(@tmp_dir, 'docx_stage')
    FileUtils.mkdir_p(File.join(docx_stage, 'word'))
    File.write(File.join(docx_stage, 'word', 'document.xml'), <<~XML)
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <w:body>
          <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Limiti di funzioni</w:t></w:r></w:p>
          <w:p><w:r><w:t>Definizione di </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>limite</w:t></w:r><w:r><w:t>.</w:t></w:r></w:p>
          <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>Teorema unicità</w:t></w:r></w:p>
        </w:body>
      </w:document>
    XML
    docx_src = File.join(@tmp_dir, 'Lezione 01 Limiti.docx')
    _, _, st = Open3.capture3('/usr/bin/zip', '-q', '-r', docx_src, 'word', chdir: docx_stage)
    assert st.success?, 'Expected zip to generate sample docx'

    word_res = @vault.import_material(
      course: 'Analisi 1',
      filename: 'Lezione 01 Limiti.docx',
      content_base64: Base64.strict_encode64(File.binread(docx_src))
    )
    assert_equal 'word_converted', word_res[:kind]
    assert_equal '02_Areas/Università/Analisi 1/Lezione 01 Limiti.md', word_res[:note][:path]
    assert_includes word_res[:note][:content], '# Limiti di funzioni'
    assert_includes word_res[:note][:content], '**limite**'
    assert File.exist?(File.join(@vault_dir, word_res[:asset_path]))

    # Import a PDF slide
    slide_res = @vault.import_material(
      course: 'Analisi 1',
      filename: 'Slide_01_Moodle.pdf',
      content_base64: Base64.strict_encode64('%PDF-1.4 sample')
    )
    assert_equal 'slide_linked', slide_res[:kind]
    assert_equal '02_Areas/Università/Analisi 1/Slide_01_Moodle.md', slide_res[:note][:path]
    assert_includes slide_res[:note][:content], '/api/asset?path='
    _, asset_full = @vault.resolve_asset_path(slide_res[:asset_path])
    assert_equal '%PDF-1.4 sample', File.binread(asset_full)
  end
end

class ServerAppTest < Minitest::Test
  MockReq = Struct.new(:request_method, :path, :query, :body)
  MockRes = Struct.new(:status, :headers, :body) do
    def [](k)
      headers[k]
    end

    def []=(k, v)
      headers[k] = v
    end
  end

  def setup
    @tmp_dir = Dir.mktmpdir('second_brain_http')
    FileUtils.mkdir_p(File.join(@tmp_dir, 'public'))
    File.write(File.join(@tmp_dir, 'public', 'index.html'), '<h1>Second Brain</h1>')
    @app = SecondBrain::ServerApp.new(root_dir: @tmp_dir, port: 0, bind_address: '127.0.0.1')
  end

  def teardown
    FileUtils.rm_rf(@tmp_dir)
  end

  def call_api(method, path, body: nil, query: {})
    req = MockReq.new(method.to_s.upcase, path, query, body ? JSON.generate(body) : '')
    res = MockRes.new(200, {}, '')
    @app.handle_request(req, res)
    [res.status, JSON.parse(res.body)]
  end

  def test_http_api_lifecycle
    code, health = call_api(:get, '/api/health')
    assert_equal 200, code
    assert health['ok']

    code, created = call_api(:post, '/api/note', body: {
      folder: '01_Projects',
      title: 'Test API',
      content: "# Test API\n- [ ] Task API\n"
    })
    assert_equal 201, code
    path = created['note']['path']

    code, vault = call_api(:get, '/api/vault')
    assert_equal 200, code
    assert vault['notes'].any? { |n| n['path'] == path }

    line = created['note']['tasks'].first['line']
    code, toggled = call_api(:post, '/api/note/toggle-task', body: { path: path, line_index: line })
    assert_equal 200, code
    assert toggled['note']['tasks'].first['done']

    # Static serving check
    req = MockReq.new('GET', '/', {}, '')
    res = MockRes.new(200, {}, '')
    @app.handle_request(req, res)
    assert_equal 200, res.status
    assert_includes res.body, 'Second Brain'

    # Course + Slide import + Asset serving check
    code, course = call_api(:post, '/api/courses', body: { name: 'Fisica 1' })
    assert_equal 201, code
    assert_equal '02_Areas/Università/Fisica 1/Fisica 1.md', course['note']['path']

    code, imported = call_api(:post, '/api/import', body: {
      course: 'Fisica 1',
      filename: 'Cinematica.pdf',
      content_base64: Base64.strict_encode64('%PDF-1.4 test')
    })
    assert_equal 201, code
    assert_equal 'slide_linked', imported['kind']

    asset_req = MockReq.new('GET', '/api/asset', { 'path' => imported['asset_path'] }, '')
    asset_res = MockRes.new(200, {}, '')
    @app.handle_request(asset_req, asset_res)
    assert_equal 200, asset_res.status
    assert_equal 'application/pdf', asset_res['Content-Type']
    assert_equal '%PDF-1.4 test', asset_res.body

    # Regression check: WEBrick delivers query params as ASCII-8BIT even for UTF-8 chars (à, —)
    code, uni = call_api(:post, '/api/courses', body: { name: 'Università — Diritto' })
    assert_equal 201, code
    ascii_path = uni['note']['path'].dup.force_encoding('ASCII-8BIT')
    get_req = MockReq.new('GET', '/api/note', { 'path' => ascii_path }, '')
    get_res = MockRes.new(200, {}, '')
    @app.handle_request(get_req, get_res)
    assert_equal 200, get_res.status
    assert_includes JSON.parse(get_res.body)['note']['title'], 'Università — Diritto'
  end
end
