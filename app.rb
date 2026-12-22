require 'bundler'

Bundler.require
require 'json'
require 'logger'
require 'rack/attack'
require 'redis'
require 'set'
require 'sinatra/reloader'
require_relative './lib/abuse_middleware'

require 'dotenv'
Dotenv.load

REDIS = Redis.new(url: ENV.fetch('REDIS_URL'))

DB = Sequel.connect(ENV.fetch('DATABASE_URL').sub(%r{mysql://}, 'mysql2://'), encoding: 'utf8mb4', max_connections: 10)
# DB.sql_log_level = :debug
# DB.loggers << Logger.new($stdout)

use Rack::Attack
Rack::Attack.cache.store = Rack::Attack::StoreProxy::RedisStoreProxy.new(REDIS)

RACK_ATTACK_LIMIT = ENV.fetch('RACK_ATTACK_LIMIT', 15).to_i
RACK_ATTACK_PERIOD = ENV.fetch('RACK_ATTACK_PERIOD', 30).to_i

Rack::Attack.throttle('requests by ip', limit: RACK_ATTACK_LIMIT, period: RACK_ATTACK_PERIOD) { |request| request.ip }

use Rack::AbuseMiddleware, redis: REDIS, limit: 10, window: 30, block_time: 3600 unless test?

CORS_HEADERS = {
  'Access-Control-Allow-Origin' => '*',
  'Access-Control-Allow-Methods' => %w[OPTIONS GET],
  'Access-Control-Allow-Headers' => ['Content-Type'],
}.freeze

set :protection, except: [:json_csrf]

configure :development do
  set :host_authorization, permitted_hosts: []
end

def get_verse_id(ref, translation_id, last = false)
  verses = DB[:verses].where(book_id: ref[:book], chapter: ref[:chapter], translation_id: translation_id)
  if (number = ref[:verse])
    record = verses.where { verse <= number }.order(Sequel.desc(:verse)).first
    record[:id] if record && (record[:verse] == number || record[:verse_end].to_i >= number)
  else
    verses.order(last ? Sequel.desc(:id) : :id).get(:id)
  end
end

def get_verses(ranges, translation_id)
  all = []
  ranges.each do |(ref_from, ref_to)|
    start_id = get_verse_id(ref_from, translation_id)
    stop_id = get_verse_id(ref_to, translation_id, :last)
    return nil unless start_id && stop_id
    all += DB[:verses].where(id: start_id..stop_id).order(:id).to_a
  end
  seen_ranges = Set.new
  all.reject { |verse| verse[:verse_end] && !seen_ranges.add?(verse[:id]) }
end

def get_translation(identifier = params[:translation])
  translation = DB['select * from translations where identifier = ?', identifier || 'WEB'].first
  halt 404, jsonp(error: 'translation not found') unless translation
  translation
end

def translation_as_json(translation)
  translation.slice(:identifier, :name, :language, :language_code, :license)
end

def data_verse(verse, book_key: :book)
  data = {
    :book_id => verse[:book_id],
    book_key => verse[:book],
    :chapter => verse[:chapter],
    :verse => verse[:verse],
    :text => verse[:text],
  }
  data[:verse_end] = verse[:verse_end] if verse[:verse_end]
  data
end

def verse_label(verse)
  [verse[:verse], verse[:verse_end]].compact.join('-')
end

def protestant_books
  @protestant_books ||= BibleRef::Canons::Protestant.new.books
end

def ot_books
  @ot_books ||= protestant_books[...protestant_books.index('MAT')]
end

def nt_books
  @nt_books ||= protestant_books[protestant_books.index('MAT')..]
end

def random_verse(translation:, books: protestant_books)
  verse =
    DB[
      'select * from verses where translation_id = :translation_id and book_id in :books order by rand() limit 1',
      { translation_id: translation[:id], books: }
    ].first
  halt 404, jsonp(error: 'error getting verse') if verse.nil?
  verse
end

# pulled from sinatra-jsonp and modified to return a UTF-8 charset
module Sinatra
  module Jsonp
    def jsonp(*args)
      if args.size > 0
        data = MultiJson.dump args[0], pretty: settings.respond_to?(:json_pretty) && settings.json_pretty
        if args.size > 1
          callback = args[1].to_s
        else
          %w[callback jscallback jsonp jsoncallback].each { |x| callback = params.delete(x) unless callback }
        end
        if callback
          callback.tr!('^a-zA-Z0-9_$\.', '')
          content_type 'text/javascript', charset: 'utf-8'
          response = "#{callback}(#{data})"
        else
          content_type 'application/json', charset: 'utf-8'
          response = data
        end
        response
      end
    end
  end
  helpers Jsonp
end

get '/' do
  unless DB.table_exists?(:verses)
    status 500
    return 'please run import.rb script according to README'
  end

  if params[:random]
    # Legacy API we need to keep supporting. Use /data/:translation/random instead.
    headers CORS_HEADERS
    translation = get_translation
    verse = random_verse(translation:)
    ref = "#{verse[:book]} #{verse[:chapter]}:#{verse_label(verse)}"
    jsonp(render_response(verses: [verse], ref: ref, translation:))
  else
    @translations = DB['select id, identifier, language, name from translations order by language, name']
    books =
      DB[
        "select distinct translation_id, book_id, book from verses where book_id in ('GEN', 'JHN') and chapter = 3 and verse = 16 order by book_id"
      ]
    @books = books.each_with_object({}) { |book, hash| hash[book[:translation_id]] = book[:book] }
    https = request.env['HTTP_X_FORWARDED_PROTO'] =~ /https/
    @host = request.base_url
    erb :index
  end
end

get '/data' do
  content_type 'application/json', charset: 'utf-8'
  headers CORS_HEADERS

  host = request.base_url
  translations =
    DB['select * from translations order by language, name'].map do |t|
      translation_as_json(t).merge(url: "#{host}/data/#{t.fetch(:identifier)}")
    end
  { translations: }.to_json
end

get '/data/:translation' do
  content_type 'application/json', charset: 'utf-8'
  headers CORS_HEADERS

  host = request.base_url
  translation = get_translation
  available_books = DB[:verses].where(translation_id: translation[:id]).select(:book_id).distinct.select_map(:book_id)
  books =
    BibleRef::LANGUAGES[translation[:language_code]].new.books.filter_map do |id, config|
      next unless protestant_books.include?(id) && available_books.include?(id)
      { id:, name: config[:name], url: "#{host}/data/#{translation.fetch(:identifier)}/#{id}" }
    end

  { translation: translation_as_json(translation), books: }.to_json
end

get '/data/:translation/random' do
  content_type 'application/json', charset: 'utf-8'
  headers CORS_HEADERS

  translation = get_translation
  verse = data_verse(random_verse(translation:))

  { translation: translation_as_json(translation), random_verse: verse }.to_json
end

get '/data/:translation/random/:book_id' do
  content_type 'application/json', charset: 'utf-8'
  headers CORS_HEADERS

  translation = get_translation

  case (book_id = params[:book_id].upcase)
  when 'OT'
    books = ot_books
  when 'NT'
    books = nt_books
  else
    books = book_id.split(',')
    book =
      DB[
        'select distinct book_id from verses where book_id in :books and translation_id = :translation_id',
        books:,
        translation_id: translation[:id]
      ].first
    halt 404, jsonp(error: 'book not found') unless book
  end

  verse = data_verse(random_verse(translation:, books:))

  { translation: translation_as_json(translation), random_verse: verse }.to_json
end

get '/data/:translation/:book_id' do
  content_type 'application/json', charset: 'utf-8'
  headers CORS_HEADERS

  host = request.base_url
  translation = get_translation
  chapters =
    DB[
      'select distinct book_id, book, chapter from verses where book_id = :book_id and translation_id = :translation_id order by chapter',
      book_id: params[:book_id],
      translation_id: translation[:id]
    ].map do |record|
      record.merge(
        url: "#{host}/data/#{translation.fetch(:identifier)}/#{record.fetch(:book_id)}/#{record.fetch(:chapter)}",
      )
    end

  halt 404, jsonp(error: 'book not found') unless chapters.any?

  { translation: translation_as_json(translation), chapters: }.to_json
end

get '/data/:translation/:book_id/:chapter' do
  content_type 'application/json', charset: 'utf-8'
  headers CORS_HEADERS

  translation = get_translation
  verses =
    DB[
      'select * from verses where book_id = :book_id and chapter = :chapter and translation_id = :translation_id order by verse',
      book_id: params[:book_id],
      chapter: params[:chapter],
      translation_id: translation[:id]
    ].map { |verse| data_verse(verse) }

  halt 404, jsonp(error: 'book/chapter not found') unless verses.any?

  { translation: translation_as_json(translation), verses: }.to_json
end

get '/favicon.ico' do
  status 204
end

options '/:ref' do
  headers CORS_HEADERS
  200
end

get '/:ref' do
  content_type 'application/json', charset: 'utf-8'
  headers CORS_HEADERS
  ref_string = params[:ref].tr('+', ' ')
  display_verse_from(ref_string)
end

def display_verse_from(ref_string)
  translation = get_translation

  if !ref_string.include?(':') && ref_string.match?(/,|-/)
    status 400
    return(
      jsonp(
        error: 'too many chapters',
        detail: 'You cannot fetch more than one whole chapter at once.',
        why: 'Because people are abusing my server. :-(',
      )
    )
  end

  ref = BibleRef::Reference.new(ref_string, language: translation[:language_code], single_chapter_book_matching:)
  if (ranges = ref.ranges)
    flattened = ranges.flatten
    number_of_chapters = flattened.last[:chapter] - flattened.first[:chapter] + 1
    if number_of_chapters > 2
      status 400
      response = {
        error: 'too many chapters',
        detail:
          'You can use ranges across a single chapter boundary, but not more than one. For example, John 3:16-4:1 is fine, but John 3:16-5:1 is not.',
        why: 'Because people are abusing my server. :-(',
      }
    elsif (verses = get_verses(ranges, translation[:id]))
      response = render_response(verses: verses, ref: ref.normalize, translation: translation)
    else
      status 404
      response = { error: 'not found' }
    end
  else
    status 404
    response = { error: 'not found' }
  end
  jsonp response
end

def single_chapter_book_matching
  case request.params['single_chapter_book_matching'] || request.env['HTTP_X_SINGLE_CHAPTER_BOOK_MATCHING']
  when 'indifferent'
    # `jude 1` => whole chapter
    :indifferent
  else
    # `jude 1` => single verse
    :special
  end
end

def render_response(verses:, ref:, translation:)
  verses.map! { |verse| data_verse(verse, book_key: :book_name) }
  vn = params[:verse_numbers]
  verse_text =
    if vn == 'true'
      verses.map { |v| "(#{verse_label(v)}) #{v[:text]}" }.join(' ')
    else
      verses.map { |v| v[:text] }.join(' ')
    end
  {
    reference: ref,
    verses: verses,
    text: verse_text,
    translation_id: translation[:identifier],
    translation_name: translation[:name],
    translation_note: translation[:license],
  }
end
