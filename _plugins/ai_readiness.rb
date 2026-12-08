# frozen_string_literal: true

# Two things for crawlers and AI agents, both derived from the page's own source:
#
# 1. date_published / date_modified from the git history of the source file, so
#    they only move when that page's content moves, never on a deploy.
#    (Needs the full history: the deploy workflow checks out with fetch-depth 0.)
# 2. Image and video sitemaps built from the media the pages really contain
#    (sitemap-images.xml, sitemap-video.xml). A sitemap is only written, and
#    only listed in sitemap.xml, when at least one page has that kind of media.
#    Images are found in the page source (markdown or <img>). Videos are
#    declared in page front matter, because a sitemap entry needs a title,
#    description and thumbnail that cannot be guessed from an embed:
#      videos:
#        - title: ...
#          description: ...
#          thumbnail: https://.../thumb.jpg
#          player: https://www.youtube.com/embed/ID   # or content: <file url>
# 3. A Markdown companion for every page at "<url>.md", written from the same
#    source as the HTML with no navigation or other chrome.

require 'open3'
require 'time'
require 'cgi'

module AiReadiness
  def self.git_time(site, path, first:)
    args = ['git', '-C', site.source, 'log', '--follow', '--format=%cI', '--', path]
    out, status = Open3.capture2e(*args)
    return nil unless status.success?

    times = out.lines.map(&:strip).reject(&:empty?)
    times.empty? ? nil : (first ? times.last : times.first)
  rescue StandardError
    nil
  end

  def self.content_items(site)
    docs = site.collections['pages'] ? site.collections['pages'].docs : []
    index = site.pages.select { |p| p.url == '/' }
    docs + index
  end

  IMAGE_MARKDOWN = /!\[([^\]]*)\]\(\s*([^)\s]+)(?:\s+"([^"]*)")?\s*\)/.freeze
  IMG_TAG = /<img\b[^>]*>/i.freeze

  def self.absolute(site, src)
    return src if src =~ %r{\Ahttps?://}i

    site.config['url'].to_s.chomp('/') + (src.start_with?('/') ? src : "/#{src}")
  end

  def self.attr(tag, name)
    tag[/\b#{name}\s*=\s*"([^"]*)"/i, 1] || tag[/\b#{name}\s*=\s*'([^']*)'/i, 1]
  end

  def self.page_images(site, source)
    found = source.to_s.scan(IMAGE_MARKDOWN).map { |alt, src, title| [src, alt, title] }
    source.to_s.scan(IMG_TAG).each do |tag|
      src = attr(tag, 'src')
      found << [src, attr(tag, 'alt'), attr(tag, 'title')] if src
    end
    found.reject { |src, _| src.to_s.empty? || src.start_with?('data:') }
         .map { |src, alt, title| { 'loc' => absolute(site, src), 'caption' => alt.to_s, 'title' => title.to_s } }
         .uniq { |i| i['loc'] }
  end

  def self.page_videos(site, item)
    Array(item.data['videos']).filter_map do |v|
      ok = v['title'] && v['description'] && v['thumbnail'] && (v['content'] || v['player'])
      unless ok
        Jekyll.logger.warn 'AiReadiness:', "#{item.url}: video needs title, description, thumbnail and content or player; skipped"
        next
      end
      v.merge('thumbnail' => absolute(site, v['thumbnail']))
    end
  end

  def self.x(text)
    CGI.escapeHTML(text.to_s)
  end

  def self.write_media_sitemaps(site)
    images = site.config['media_images'] || {}
    videos = site.config['media_videos'] || {}
    unless images.empty?
      body = images.map do |url, list|
        imgs = list.map do |i|
          out = "    <image:image>\n      <image:loc>#{x(i['loc'])}</image:loc>\n"
          out += "      <image:caption>#{x(i['caption'])}</image:caption>\n" unless i['caption'].empty?
          out += "      <image:title>#{x(i['title'])}</image:title>\n" unless i['title'].empty?
          out + "    </image:image>\n"
        end.join
        "  <url>\n    <loc>#{x(site.config['url'].to_s.chomp('/') + url)}</loc>\n#{imgs}  </url>\n"
      end.join
      File.write(File.join(site.dest, 'sitemap-images.xml'),
                 "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\" xmlns:image=\"http://www.google.com/schemas/sitemap-image/1.1\">\n#{body}</urlset>\n")
    end
    return if videos.empty?

    body = videos.map do |url, list|
      vids = list.map do |v|
        out = "    <video:video>\n      <video:thumbnail_loc>#{x(v['thumbnail'])}</video:thumbnail_loc>\n"
        out += "      <video:title>#{x(v['title'])}</video:title>\n      <video:description>#{x(v['description'])}</video:description>\n"
        out += "      <video:content_loc>#{x(v['content'])}</video:content_loc>\n" if v['content']
        out += "      <video:player_loc>#{x(v['player'])}</video:player_loc>\n" if v['player']
        out += "      <video:duration>#{x(v['duration'])}</video:duration>\n" if v['duration']
        out + "    </video:video>\n"
      end.join
      "  <url>\n    <loc>#{x(site.config['url'].to_s.chomp('/') + url)}</loc>\n#{vids}  </url>\n"
    end.join
    File.write(File.join(site.dest, 'sitemap-video.xml'),
               "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\" xmlns:video=\"http://www.google.com/schemas/sitemap-video/1.1\">\n#{body}</urlset>\n")
  end

  def self.companion_path(url)
    url == '/' ? 'index.md' : "#{url.sub(%r{\A/}, '')}.md"
  end
end

Jekyll::Hooks.register :site, :pre_render do |site|
  AiReadiness.content_items(site).each do |item|
    path = item.respond_to?(:relative_path) ? item.relative_path : item.path
    item.data['date_published'] = AiReadiness.git_time(site, path, first: true)
    item.data['date_modified'] = AiReadiness.git_time(site, path, first: false)
    item.data['markdown_source'] = item.content.dup
  end

  home = AiReadiness.content_items(site).find { |i| i.url == '/' }
  site.config['home_date_modified'] = home && home.data['date_modified']

  images = {}
  videos = {}
  AiReadiness.content_items(site).each do |item|
    imgs = AiReadiness.page_images(site, item.data['markdown_source'])
    vids = AiReadiness.page_videos(site, item)
    images[item.url] = imgs unless imgs.empty?
    videos[item.url] = vids unless vids.empty?
  end
  site.config['media_images'] = images
  site.config['media_videos'] = videos
  site.config['media_image_pages'] = images.size
  site.config['media_video_pages'] = videos.size
end

Jekyll::Hooks.register :site, :post_write do |site|
  AiReadiness.write_media_sitemaps(site)
  AiReadiness.content_items(site).each do |item|
    out = File.join(site.dest, AiReadiness.companion_path(item.url))
    title = item.data['title'].to_s.strip
    File.write(out, "# #{title}\n\n#{item.data['markdown_source'].to_s.strip}\n")
  end
end
