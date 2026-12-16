require 'webrick'
require 'json'
require 'base64'
require 'securerandom'
require 'fileutils'
require 'time'

ROOT = Dir.pwd
UPLOADS_DIR = File.join(ROOT, 'uploads')
PORT = (ENV['PORT'] && ENV['PORT'].to_i > 0) ? ENV['PORT'].to_i : 8000
MAX_SIZE = 100 * 1024 * 1024

# --- 儲存後端設定 ---
# 設定以下四個環境變數即啟用 Cloudflare R2；未設定則退回本機 uploads/ 目錄
R2_ACCOUNT_ID = ENV['R2_ACCOUNT_ID']&.strip
R2_ACCESS_KEY_ID = ENV['R2_ACCESS_KEY_ID']&.strip
R2_SECRET_ACCESS_KEY = ENV['R2_SECRET_ACCESS_KEY']&.strip
R2_BUCKET = ENV['R2_BUCKET']&.strip
# 公開網址前綴，例如 https://pub-xxxxxxxx.r2.dev 或你的自訂網域
R2_PUBLIC_BASE_URL = (ENV['R2_PUBLIC_BASE_URL'] || '').strip.sub(%r{/+\z}, '')

USE_R2 = [R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_BUCKET].all? { |v| v && !v.empty? }

if USE_R2
  require 'aws-sdk-s3'
  S3_CLIENT = Aws::S3::Client.new(
    access_key_id: R2_ACCESS_KEY_ID,
    secret_access_key: R2_SECRET_ACCESS_KEY,
    region: 'auto',
    endpoint: "https://#{R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
  )
  S3_PRESIGNER = Aws::S3::Presigner.new(client: S3_CLIENT)

  # 啟動時檢查憑證格式，避免之後只看到 R2 回傳的模糊錯誤
  warn "[R2] R2_ACCESS_KEY_ID 長度為 #{R2_ACCESS_KEY_ID.length}（R2 應為 32 字元）" unless R2_ACCESS_KEY_ID.length == 32
  warn "[R2] R2_SECRET_ACCESS_KEY 長度為 #{R2_SECRET_ACCESS_KEY.length}（R2 應為 64 字元）" unless R2_SECRET_ACCESS_KEY.length == 64
  warn "[R2] 已啟用 Cloudflare R2 模式，bucket=#{R2_BUCKET}"
else
  FileUtils.mkdir_p(UPLOADS_DIR)
end

def valid_name?(value)
  value.is_a?(String) && value =~ /\A[0-9A-Za-z._-]+\z/ ? true : false
end

def normalize_folder(value)
  valid_name?(value) ? value : 'default'
end

def extension_for(mime, filename)
  case mime
  when 'image/png' then 'png'
  when 'image/jpeg' then 'jpg'
  when 'image/gif' then 'gif'
  when 'image/webp' then 'webp'
  when 'image/svg+xml' then 'svg'
  else
    ext = File.extname(filename.to_s).sub('.', '')
    ext.empty? ? 'bin' : ext
  end
end

def object_key(folder, filename)
  "#{folder}/#{filename}"
end

def public_url(folder, filename)
  if USE_R2
    "#{R2_PUBLIC_BASE_URL}/#{object_key(folder, filename)}"
  else
    "/uploads/#{object_key(folder, filename)}"
  end
end

def storage_put(folder, filename, data, mime)
  if USE_R2
    S3_CLIENT.put_object(
      bucket: R2_BUCKET,
      key: object_key(folder, filename),
      body: data,
      content_type: mime
    )
  else
    dir = File.join(UPLOADS_DIR, folder)
    FileUtils.mkdir_p(dir)
    File.open(File.join(dir, filename), 'wb') { |f| f.write(data) }
  end
  public_url(folder, filename)
end

def storage_list(folder)
  if USE_R2
    resp = S3_CLIENT.list_objects_v2(bucket: R2_BUCKET, prefix: "#{folder}/")
    (resp.contents || []).map do |obj|
      name = obj.key.split('/').last
      next if name.nil? || name.empty? || name.start_with?('.')
      { name: name, url: public_url(folder, name), size: obj.size, mtime: obj.last_modified.iso8601, folder: folder }
    end.compact
  else
    dir = File.join(UPLOADS_DIR, folder)
    FileUtils.mkdir_p(dir)
    Dir.children(dir)
       .select { |f| File.file?(File.join(dir, f)) && !f.start_with?('.') }
       .map do |f|
         path = File.join(dir, f)
         { name: f, url: public_url(folder, f), size: File.size(path), mtime: File.mtime(path).iso8601, folder: folder }
       end
  end
end

def storage_delete(folder, filename)
  if USE_R2
    S3_CLIENT.delete_object(bucket: R2_BUCKET, key: object_key(folder, filename))
    true
  else
    path = File.join(UPLOADS_DIR, folder, filename)
    return false unless File.file?(path)
    File.delete(path)
    true
  end
end

def storage_folders
  if USE_R2
    resp = S3_CLIENT.list_objects_v2(bucket: R2_BUCKET, delimiter: '/')
    prefixes = (resp.common_prefixes || []).map { |p| p.prefix.sub(%r{/+\z}, '') }
    (prefixes.select { |p| valid_name?(p) } | ['default']).sort
  else
    dirs = Dir.children(UPLOADS_DIR).select { |d| File.directory?(File.join(UPLOADS_DIR, d)) && valid_name?(d) }
    (dirs | ['default']).sort
  end
end

def storage_create_folder(folder)
  if USE_R2
    # R2 是扁平命名空間，用一個標記物件代表空相簿
    S3_CLIENT.put_object(bucket: R2_BUCKET, key: "#{folder}/.keep", body: '')
  else
    FileUtils.mkdir_p(File.join(UPLOADS_DIR, folder))
  end
end

server = WEBrick::HTTPServer.new(
  Port: PORT,
  DocumentRoot: ROOT,
  AccessLog: [],
  Logger: WEBrick::Log.new($stderr, WEBrick::Log::INFO)
)

# 前端用來決定要走「直傳 R2」還是「上傳到伺服器」
server.mount_proc '/api/config' do |req, res|
  res['Content-Type'] = 'application/json'
  res.body = JSON.dump({ storage: USE_R2 ? 'r2' : 'local', maxSize: MAX_SIZE })
end

# 產生 R2 presigned PUT URL，瀏覽器直接上傳，不經過伺服器記憶體
server.mount_proc '/api/presign' do |req, res|
  unless req.request_method == 'POST'
    res.status = 405
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ error: 'Method Not Allowed' })
    next
  end

  unless USE_R2
    res.status = 400
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ error: 'R2 未設定' })
    next
  end

  begin
    payload = JSON.parse(req.body)
    folder = normalize_folder(payload['folder'])
    filename = payload['filename'].to_s
    mime = payload['type'].to_s
    mime = 'application/octet-stream' if mime.empty?
    unless valid_name?(filename)
      res.status = 400
      res['Content-Type'] = 'application/json'
      res.body = JSON.dump({ error: 'Invalid filename' })
      next
    end

    key = object_key(folder, filename)
    # Aws::S3::Presigner 的正確方法為 presigned_url，第一個參數是 S3 操作名稱
    upload_url = S3_PRESIGNER.presigned_url(
      :put_object,
      bucket: R2_BUCKET,
      key: key,
      expires_in: 900,
      content_type: mime
    )
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ uploadUrl: upload_url, url: public_url(folder, filename), folder: folder })
  rescue => e
    res.status = 500
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ error: e.class.name, message: e.message })
  end
end

server.mount_proc '/api/upload' do |req, res|
  unless req.request_method == 'POST'
    res.status = 405
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ error: 'Method Not Allowed' })
    next
  end

  begin
    ct = req['content-type'] || ''
    if ct.include?('multipart/form-data')
      boundary = ct[/boundary=([^;]+)/, 1]
      body = req.body
      unless boundary && body
        res.status = 400
        res['Content-Type'] = 'application/json'
        res.body = JSON.dump({ error: 'Invalid multipart' })
        next
      end

      parts = body.split("--#{boundary}")
      folder = 'default'
      file_part = nil

      # 先掃描所有欄位，再取檔案；避免 folder 欄位排在檔案之後時被漏掉
      parts.each do |part|
        next if part.nil? || part.strip.empty? || part.strip == '--'
        head, content = part.split("\r\n\r\n", 2)
        next unless head && content
        # 注意：切掉空行後 head 已無結尾 \r\n，故只檢查是否含此標頭
        next unless head.include?('Content-Disposition')

        field = head[/name="([^"]+)"/, 1]
        data = content.sub(/\r\n--\s*\z/, '')

        if field == 'folder'
          folder = normalize_folder(data.strip)
        elsif field == 'file'
          filename = head[/filename="([^"]+)"/, 1]
          file_part = { filename: filename, mime: head[/Content-Type:\s*([^\r\n]+)/i, 1] || 'application/octet-stream', data: data } if filename
        end
      end

      if file_part.nil?
        res.status = 400
        res['Content-Type'] = 'application/json'
        res.body = JSON.dump({ error: 'No file part' })
      elsif file_part[:data].bytesize > MAX_SIZE
        res.status = 413
        res['Content-Type'] = 'application/json'
        res.body = JSON.dump({ error: 'File too large (max 100MB)' })
      else
        out = "#{Time.now.to_i}-#{SecureRandom.hex(6)}.#{extension_for(file_part[:mime], file_part[:filename])}"
        url = storage_put(folder, out, file_part[:data], file_part[:mime])
        res['Content-Type'] = 'application/json'
        res.body = JSON.dump({ url: url, name: file_part[:filename], size: file_part[:data].bytesize, folder: folder })
      end
    else
      payload = JSON.parse(req.body)
      name = payload['name'] || 'image'
      data_url = payload['data'].to_s
      type = payload['type'] || 'application/octet-stream'
      folder = normalize_folder(payload['folder'])

      unless data_url.include?(',')
        res.status = 400
        res['Content-Type'] = 'application/json'
        res.body = JSON.dump({ error: 'Invalid data' })
        next
      end

      header, base64 = data_url.split(',', 2)
      mime = header[/data:(.*?);base64/, 1] || type
      decoded = Base64.decode64(base64)

      if decoded.bytesize > MAX_SIZE
        res.status = 413
        res['Content-Type'] = 'application/json'
        res.body = JSON.dump({ error: 'File too large (max 100MB)' })
      else
        filename = "#{Time.now.to_i}-#{SecureRandom.hex(6)}.#{extension_for(mime, name)}"
        url = storage_put(folder, filename, decoded, mime)
        res['Content-Type'] = 'application/json'
        res.body = JSON.dump({ url: url, name: name, size: decoded.bytesize, folder: folder })
      end
    end
  rescue => e
    res.status = 500
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ error: e.class.name, message: e.message })
  end
end

server.mount_proc '/api/list' do |req, res|
  unless req.request_method == 'GET'
    res.status = 405
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ error: 'Method Not Allowed' })
    next
  end
  res['Content-Type'] = 'application/json'
  begin
    folder = normalize_folder(req.query['folder'])
    res.body = JSON.dump(storage_list(folder))
  rescue => e
    res.status = 500
    res.body = JSON.dump({ error: e.class.name, message: e.message })
  end
end

server.mount_proc '/api/folders' do |req, res|
  case req.request_method
  when 'GET'
    res['Content-Type'] = 'application/json'
    begin
      res.body = JSON.dump(storage_folders)
    rescue => e
      res.status = 500
      res.body = JSON.dump({ error: e.class.name, message: e.message })
    end
  when 'POST'
    folder = nil
    ct = req['content-type'] || ''
    begin
      if ct.include?('application/json')
        folder = JSON.parse(req.body)['folder']
      elsif ct.include?('application/x-www-form-urlencoded')
        folder = WEBrick::HTTPUtils.parse_query(req.body)['folder']
      end
    rescue
    end

    unless valid_name?(folder)
      res.status = 400
      res['Content-Type'] = 'application/json'
      res.body = JSON.dump({ error: 'Invalid folder name' })
      next
    end

    storage_create_folder(folder)
    res.status = 201
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ ok: true, folder: folder })
  else
    res.status = 405
    res['Content-Type'] = 'application/json'
    res.body = JSON.dump({ error: 'Method Not Allowed' })
  end
end

class ApiImageServlet < WEBrick::HTTPServlet::AbstractServlet
  def initialize(server)
    super(server)
  end

  # DELETE /api/image/<folder>/<filename>
  def do_DELETE(req, res)
    res['Content-Type'] = 'application/json'
    m = req.path.match(%r{^/api/image/([^/]+)/([^/]+)$})
    unless m
      res.status = 400
      res.body = JSON.dump({ error: 'Filename required' })
      return
    end

    folder = m[1]
    fname = m[2]
    unless valid_name?(folder) && valid_name?(fname)
      res.status = 400
      res.body = JSON.dump({ error: 'Invalid filename' })
      return
    end

    if storage_delete(folder, fname)
      res.body = JSON.dump({ ok: true })
    else
      res.status = 404
      res.body = JSON.dump({ error: 'Not found' })
    end
  end
end

server.mount('/api/image', ApiImageServlet)

# 本機模式才需要自己供應檔案；R2 模式圖片由 R2 公開網址直接提供
server.mount('/uploads', WEBrick::HTTPServlet::FileHandler, UPLOADS_DIR) unless USE_R2

trap('INT') { server.shutdown }
server.start
