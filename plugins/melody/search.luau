local api = require("./api")

local search = {}

local TRACK_LIMIT = 40
local ALBUM_LIMIT = 8
local ALBUM_TRACKS = 500
local PAGE = 1000
local LIBRARY_TTL_MS = 10 * 60 * 1000

export type Album = { id: string, name: string, artists: string, year: number? }
export type Results = { query: string, albums: { Album }, tracks: { any } }
type Entry = { item: any, title: string, hay: string }
export type Library = { albums: { Entry }, tracks: { Entry } }

-- A string literal of PocketBase's filter syntax.
local function quote(text: string): string
	return '"' .. text:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function artist_names(record): string
	local names = {}
	local expand = type(record.expand) == "table" and record.expand or {}
	for _, artist in ipairs(expand.artists or {}) do
		if type(artist) == "table" and type(artist.name) == "string" then
			table.insert(names, artist.name)
		end
	end
	return table.concat(names, ", ")
end

local function items(reply: api.Reply): { any }
	local list = type(reply.data) == "table" and reply.data.items
	return if type(list) == "table" then list else {}
end

-- Every record of a collection, its pages fetched side by side once the first one says how many there are.
local function fetch_all(session: api.Session, path: string, done: ({ any }?, api.Reply?) -> ())
	local pages: { { any } } = {}
	local pending, failure = 0, nil
	local function page(n: number, after: (number) -> ())
		api.request(session, "GET", path .. "&perPage=" .. PAGE .. "&page=" .. n, nil, function(reply)
			if not reply.ok then
				failure = failure or reply
			else
				pages[n] = items(reply)
			end
			after(if type(reply.data) == "table" then tonumber(reply.data.totalPages) or 1 else 1)
		end)
	end
	local function finish()
		if failure then
			done(nil, failure)
			return
		end
		local all = {}
		for n = 1, #pages do
			table.move(pages[n] or {}, 1, #(pages[n] or {}), #all + 1, all)
		end
		done(all, nil)
	end
	page(1, function(total)
		if failure or total <= 1 then
			finish()
			return
		end
		pending = total - 1
		for n = 2, total do
			page(n, function()
				pending -= 1
				if pending == 0 then
					finish()
				end
			end)
		end
	end)
end

local cached: Library? = nil
local cached_at = 0
local cached_for: string? = nil
local waiting: { (Library?, api.Reply?) -> () }? = nil

-- The whole library, loaded once and kept for a while, so typing filters it without a request.
function search.library(session: api.Session, done: (Library?, api.Reply?) -> ())
	local owner = session.server .. "\0" .. session.token
	if cached and cached_for == owner and tern.now() - cached_at < LIBRARY_TTL_MS then
		done(cached, nil)
		return
	end
	if waiting then
		table.insert(waiting, done)
		return
	end
	local callbacks = { done }
	waiting = callbacks
	local library: Library = { albums = {}, tracks = {} }
	local pending, failure = 2, nil
	local function settle(reply: api.Reply?)
		failure = failure or reply
		pending -= 1
		if pending > 0 then
			return
		end
		waiting = nil
		if not failure then
			cached, cached_at, cached_for = library, tern.now(), owner
		end
		for _, fn in callbacks do
			if failure then
				fn(nil, failure)
			else
				fn(library, nil)
			end
		end
	end
	fetch_all(session, "/api/collections/albums/records?sort=name&expand=artists"
		.. "&fields=id,name,year,expand.artists.name", function(records, reply)
		for _, record in records or {} do
			if type(record) == "table" and type(record.id) == "string" then
				local album = {
					id = record.id,
					name = if type(record.name) == "string" and record.name ~= "" then record.name else "Untitled",
					artists = artist_names(record),
					year = if type(record.year) == "number" and record.year > 0 then record.year else nil,
				}
				local title = album.name:lower()
				table.insert(library.albums, { item = album, title = title, hay = title .. "\n" .. album.artists:lower() })
			end
		end
		settle(reply)
	end)
	fetch_all(session, "/api/collections/tracks/records?sort=title&expand=album,artists"
		.. "&fields=id,title,duration,album,expand.album.name,expand.artists.name", function(records, reply)
		for _, record in records or {} do
			if type(record) == "table" and type(record.id) == "string" then
				local track = api.track_from(record)
				local title = track.title:lower()
				table.insert(library.tracks, {
					item = track,
					title = title,
					hay = title .. "\n" .. track.artists:lower() .. "\n" .. (track.album or ""):lower(),
				})
			end
		end
		settle(reply)
	end)
end

-- The first `limit` entries holding every word of the query: titles starting with it, then
-- titles holding it, then the rest, each in library order.
local function pick(entries: { Entry }, query: string, words: { string }, limit: number): { any }
	local buckets = { {}, {}, {} }
	for _, entry in entries do
		local hay = entry.hay
		local all = true
		for _, word in words do
			if not hay:find(word, 1, true) then
				all = false
				break
			end
		end
		if all then
			local at = entry.title:find(query, 1, true)
			local bucket = buckets[if at == 1 then 1 elseif at then 2 else 3]
			if #bucket < limit then
				table.insert(bucket, entry.item)
			end
			if #buckets[1] >= limit then
				break
			end
		end
	end
	local out = {}
	for _, bucket in buckets do
		for _, item in bucket do
			if #out >= limit then
				return out
			end
			table.insert(out, item)
		end
	end
	return out
end

-- Tracks and albums whose title, album or artist holds every word of `query`.
function search.filter(library: Library, query: string): Results
	local q = query:lower():match("^%s*(.-)%s*$")
	local words = {}
	for word in q:gmatch("%S+") do
		table.insert(words, word)
	end
	return {
		query = query,
		albums = pick(library.albums, q, words, ALBUM_LIMIT),
		tracks = pick(library.tracks, q, words, TRACK_LIMIT),
	}
end

-- An album's tracks in disc and track order, each with its `disc` and `number` when tagged.
function search.album_tracks(session: api.Session, album: string, done: ({ any }?, api.Reply?) -> ())
	api.request(session, "GET", "/api/collections/tracks/records?perPage=" .. ALBUM_TRACKS
		.. "&skipTotal=1&expand=album,artists"
		.. "&fields=id,title,duration,album,metadata,expand.album.name,expand.artists.name"
		.. "&filter=" .. api.encode("album = " .. quote(album)), nil, function(reply)
		if not reply.ok then
			done(nil, reply)
			return
		end
		local list = {}
		for _, record in items(reply) do
			if type(record) == "table" and type(record.id) == "string" then
				local meta = type(record.metadata) == "table" and record.metadata or {}
				local track = api.track_from(record)
				track.disc = tonumber(meta.discNumber) or 1
				track.number = tonumber(meta.trackNumber)
				table.insert(list, track)
			end
		end
		table.sort(list, function(a, b)
			if a.disc ~= b.disc then
				return a.disc < b.disc
			end
			if a.number and b.number and a.number ~= b.number then
				return a.number < b.number
			end
			if (a.number == nil) ~= (b.number == nil) then
				return a.number ~= nil
			end
			if a.title ~= b.title then
				return a.title < b.title
			end
			return a.id < b.id
		end)
		done(list, nil)
	end)
end

return search
