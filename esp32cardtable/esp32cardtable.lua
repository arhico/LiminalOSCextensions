-- ESP32 card table: the cards on a table, read by the ESP32 card detector board (ESP32_CAM_CARD_DETECTOR), as OSC.
-- Polls the board's /api/result (or takes the card detector extension's results, sent to /ext/esp32cardtable/result),
-- follows each card by its place, waits until the layout settles (a hand over the table changes nothing), groups the
-- cards into zones (drawn over the board's picture) and piles, and sends the layout on each change:
-- /cards/zone/drums/row "AH 3S . QD" and the rest (docs/PLAN.md, "ESP32 card table extension").
-- Steps from: a zone's row (or the whole table's) as a LiminalSequencer track's steps, through its OSC server: a card
-- plays its rank (A: the base note, 2: a semitone up, ... K: 12), a sideways card or a gap rests.
-- /ext/esp32cardtable/reset forgets the table, /ext/esp32cardtable/resend sends the layout again,
-- /ext/esp32cardtable/picture takes a new picture for the zones.

local ext = {
    id = "esp32cardtable",
    name = "ESP32 card table",
    tickMs = 200,
    settings = {
        { id = "source", name = "Cards from", type = "choice", choices = { "Board" , "Card detector" }, default = "Board" },
        { id = "board", name = "Board", type = "text", default = "http://cards.local" },
        { id = "deck", name = "Deck", type = "choice", choices = { "Default" }, default = "Default", open = true },
        { id = "decks", name = "Decks in play", type = "number", min = 1, max = 8, default = 1 },
        { id = "pause", name = "Pause between frames", type = "number", min = 0, max = 60, default = 0 },
        { id = "zones", name = "Zones", type = "regions" },
        { id = "steps", name = "Steps from", type = "choice", choices = { "Off" , "Whole table" }, default = "Off", open = true },
        { id = "track", name = "Steps track", type = "text", default = "" },
    },
}

local onConfidence = 0.6      -- a card not yet placed needs this much
local keptConfidence = 0.4    -- a placed card stays seen down to this
local hitFrames = 3           -- placed once seen in 2 of these
local missesToRemove = 3
local votes = 5               -- a card's class: the most read of its last readings
local joinGap = 0.5           -- cards closer than this (in card widths) are one pile
local fanSpread = 20          -- a pile whose angles spread more (degrees) is a fan, ordered by angle
local frameWidth , frameHeight = 1600 , 1200     -- the result's frame (older boards name none: UXGA)
local detectorSilence = 10    -- seconds without a result from the card detector before it is missed

local config = {}
local zones , zoneNames = {} , {}     -- name: { x0 , y0 , x1 , y1 } in 0..1; the names sorted
local tracks , nextId = {} , 1
local lastKey                          -- the last frame's layout
local committed                        -- the layout told last
local committedMessages = {}
local lastStatus
local busy , nextAt , generation = false , 0 , 0     -- a frame asked for; the next one's time; the board's settings
local lastResultAt = 0        -- the card detector's last result
local picturing = false       -- a picture asked of the board
local stepsSent               -- the steps told last (the command's JSON)

-- Half the extent of a card along the unit direction ( dx , dy )
local function reach( w , h , angle , dx , dy )
    local a = math.rad( angle )
    local ux , uy = math.cos( a ) , math.sin( a )
    return math.abs( dx * ux + dy * uy ) * w / 2 + math.abs( -dx * uy + dy * ux ) * h / 2
end

-- A card's axis: the board may read a card upside down (180 degrees off), so a fan orders cards by their axes
local function axis( a )
    return ( a + 90 ) % 180 - 90
end

-- A zone's name in an address: OSC allows no spaces, wildcards or slashes there
local function addressOf( name )
    return ( name:gsub( "[^%w%-_%.]" , "_" ) )
end

local function zoneOf( x , y )
    local u , v = x / frameWidth , y / frameHeight
    for _ , name in ipairs( zoneNames ) do
        local z = zones[ name ]
        if u >= math.min( z[ 1 ] , z[ 3 ] ) and u <= math.max( z[ 1 ] , z[ 3 ] ) and v >= math.min( z[ 2 ] , z[ 4 ] ) and v <= math.max( z[ 2 ] , z[ 4 ] ) then
            return name
        end
    end
    return ""
end

-- A card lying sideways: wider than tall on the table
local function sideways( c )
    return reach( c.w , c.h , c.angle , 1 , 0 ) > reach( c.w , c.h , c.angle , 0 , 1 )
end

-- A card's rank, A..K as 1..13; nil for a joker or a class unknown
local function rankOf( cls )
    local r = cls:match( "^(%w+)[HSDC]$" )
    local named = { A = 1 , J = 11 , Q = 12 , K = 13 }
    local n = named[ r ] or tonumber( r )
    return n and n >= 1 and n <= 13 and n or nil
end

-- The most read class; of equals, the latest
local function vote( classes )
    local count , best , most = {} , nil , 0
    for _ , c in ipairs( classes ) do
        count[ c ] = ( count[ c ] or 0 ) + 1
        if count[ c ] >= most then
            best , most = c , count[ c ]
        end
    end
    return best
end

-- The frame's cards matched to the tracks by place (nearest within half a card), not by class: several decks may be
-- in play, a repeated class is two cards
local function track( cards )
    local near = {}
    for t , k in ipairs( tracks ) do
        local radius = math.min( k.w , k.h ) / 2
        for s , c in ipairs( cards ) do
            local d = math.sqrt( ( c.x - k.x ) ^ 2 + ( c.y - k.y ) ^ 2 )
            if d < radius and c.conf >= keptConfidence then
                near[ #near + 1 ] = { d = d , t = t , s = s }
            end
        end
    end
    table.sort( near , function( a , b ) return a.d < b.d end )
    local seenBy , taken = {} , {}
    for _ , p in ipairs( near ) do
        if not seenBy[ p.t ] and not taken[ p.s ] then
            seenBy[ p.t ] , taken[ p.s ] = p.s , true
        end
    end

    for t , k in ipairs( tracks ) do
        local hit = false
        local c = seenBy[ t ] and cards[ seenBy[ t ] ]
        if c then
            hit = c.conf >= ( k.on and keptConfidence or onConfidence )
            k.x , k.y , k.w , k.h , k.angle = c.x , c.y , c.w , c.h , c.angle
            table.insert( k.classes , c.cls )
            if #k.classes > votes then
                table.remove( k.classes , 1 )
            end
        end
        table.insert( k.hits , hit )
        if #k.hits > hitFrames then
            table.remove( k.hits , 1 )
        end
        k.misses = hit and 0 or k.misses + 1
        local hits = 0
        for _ , h in ipairs( k.hits ) do
            hits = hits + ( h and 1 or 0 )
        end
        if not k.on and hits >= 2 then
            k.on = true
        elseif k.on and k.misses >= missesToRemove then
            k.on = false
        end
    end
    local kept = {}
    for _ , k in ipairs( tracks ) do
        if k.on or k.misses < 2 then     -- one that can't reach 2 of 3 any more goes
            kept[ #kept + 1 ] = k
        end
    end
    tracks = kept

    for s , c in ipairs( cards ) do
        if not taken[ s ] and c.conf >= onConfidence then
            tracks[ #tracks + 1 ] = { id = nextId , x = c.x , y = c.y , w = c.w , h = c.h , angle = c.angle , hits = { true } ,
                                      misses = 0 , classes = { c.cls } , on = false }
            nextId = nextId + 1
        end
    end
end

-- The placed cards grouped: piles (each in its order), zones' rows, and a key of what a commit tells
local function layout()
    local cards = {}
    for _ , k in ipairs( tracks ) do
        if k.on then
            cards[ #cards + 1 ] = { track = k.id , cls = vote( k.classes ) , x = k.x , y = k.y , w = k.w , h = k.h , angle = k.angle ,
                                    zone = zoneOf( k.x , k.y ) }
        end
    end

    -- a card's width: the short side, the same for every card of a deck whatever the camera's height
    local widths = {}
    for _ , c in ipairs( cards ) do
        widths[ #widths + 1 ] = math.min( c.w , c.h )
    end
    table.sort( widths )
    local width = math.max( 1 , widths[ math.floor( #widths / 2 ) + 1 ] or 1 )

    -- piles: single linkage, cards with a gap under joinGap card widths
    local root = {}
    for i = 1 , #cards do
        root[ i ] = i
    end
    local function find( i )
        while root[ i ] ~= i do
            root[ i ] = root[ root[ i ] ]
            i = root[ i ]
        end
        return i
    end
    for i = 1 , #cards do
        for j = i + 1 , #cards do
            local a , b = cards[ i ] , cards[ j ]
            local d = math.sqrt( ( b.x - a.x ) ^ 2 + ( b.y - a.y ) ^ 2 )
            local dx , dy = 1 , 0
            if d > 0 then
                dx , dy = ( b.x - a.x ) / d , ( b.y - a.y ) / d
            end
            if d - reach( a.w , a.h , a.angle , dx , dy ) - reach( b.w , b.h , b.angle , dx , dy ) < joinGap * width then
                root[ find( i ) ] = find( j )
            end
        end
    end
    local groups , piles = {} , {}
    for i , c in ipairs( cards ) do
        local r = find( i )
        if not groups[ r ] then
            groups[ r ] = {}
            piles[ #piles + 1 ] = groups[ r ]
        end
        table.insert( groups[ r ] , c )
    end
    for _ , pile in ipairs( piles ) do
        -- a row left to right, a fan by angle (tilted left first)
        local first , mean = pile[ 1 ].angle , 0
        for _ , c in ipairs( pile ) do
            mean = mean + axis( c.angle - first )
        end
        mean = first + mean / #pile
        local low , high = 0 , 0
        for _ , c in ipairs( pile ) do
            low , high = math.min( low , axis( c.angle - mean ) ) , math.max( high , axis( c.angle - mean ) )
        end
        if high - low > fanSpread then
            table.sort( pile , function( a , b ) return axis( a.angle - mean ) < axis( b.angle - mean ) end )
        else
            table.sort( pile , function( a , b ) return a.x < b.x end )
        end
        pile.left = math.huge
        for _ , c in ipairs( pile ) do
            pile.left = math.min( pile.left , c.x )
        end
    end
    table.sort( piles , function( a , b ) return a.left < b.left end )

    local out = { cards = {} , piles = {} , rows = {} , counts = {} }
    for p , pile in ipairs( piles ) do
        local names = {}
        for _ , c in ipairs( pile ) do
            c.pile = p
            names[ #names + 1 ] = c.cls
            out.cards[ #out.cards + 1 ] = c
        end
        out.piles[ p ] = table.concat( names , " " )
    end

    -- a row: the cards of a zone (nil: all) left to right, a gap of a card's width or more as false
    local function rowOf( zone )
        local row = {}
        for _ , c in ipairs( out.cards ) do
            if zone == nil or c.zone == zone then
                row[ #row + 1 ] = c
            end
        end
        table.sort( row , function( a , b ) return a.x < b.x end )
        local parts = {}
        for i , c in ipairs( row ) do
            if i > 1 then
                local a = row[ i - 1 ]
                local gap = c.x - a.x - reach( a.w , a.h , a.angle , 1 , 0 ) - reach( c.w , c.h , c.angle , 1 , 0 )
                for _ = 1 , math.floor( gap / width ) do
                    parts[ #parts + 1 ] = false
                end
            end
            parts[ #parts + 1 ] = c
        end
        return parts , #row
    end
    for _ , name in ipairs( zoneNames ) do
        local parts , count = rowOf( name )
        local names = {}
        for i , c in ipairs( parts ) do
            names[ i ] = c and c.cls or "."
        end
        out.rows[ name ] = table.concat( names , " " )
        out.counts[ name ] = count
    end

    -- the steps: a card on (its rank the pitch), a sideways card or a gap off
    if config.steps == "Whole table" or zones[ config.steps ] then
        local parts = rowOf( zones[ config.steps ] and config.steps or nil )
        local pattern , pitches = {} , {}
        for i = 1 , math.min( #parts , 64 ) do
            local c = parts[ i ]
            local rank = c and not sideways( c ) and rankOf( c.cls )
            pattern[ i ] = rank and "x" or "."
            if rank then
                pitches[ tostring( i ) ] = rank - 1
            end
        end
        if #pattern > 0 then
            out.steps = losc.json.encode( { track = config.track or "" ,
                                            steps = { on = true , pattern = table.concat( pattern ) , pitches = pitches } } )
        end
    end

    local key = {}
    for _ , c in ipairs( out.cards ) do
        key[ #key + 1 ] = c.cls .. "|" .. c.zone .. "|" .. c.pile
    end
    for _ , name in ipairs( zoneNames ) do
        key[ #key + 1 ] = name .. ":" .. out.rows[ name ]
    end
    key[ #key + 1 ] = out.steps or ""
    out.key = table.concat( key , ";" )
    return out
end

local function send( messages )
    for _ , m in ipairs( messages ) do
        losc.emit( unpack( m ) )
    end
end

local function status( s )
    if s ~= lastStatus then
        lastStatus = s
        send( { { "/cards/status" , s } } )
    end
end

local function commit( next )
    local out , before , after = {} , {} , {}
    local old = committed and committed.cards or {}
    for _ , c in ipairs( old ) do
        before[ c.track ] = c
    end
    for _ , c in ipairs( next.cards ) do
        after[ c.track ] = c
    end
    for _ , c in ipairs( old ) do
        local a = after[ c.track ]
        if not a or a.cls ~= c.cls then
            out[ #out + 1 ] = { "/cards/removed" , c.cls , c.zone , c.pile }
        end
    end
    for _ , c in ipairs( next.cards ) do
        local b = before[ c.track ]
        if not b or b.cls ~= c.cls then
            out[ #out + 1 ] = { "/cards/placed" , c.cls , c.zone , c.pile }
        end
    end

    local state = {}
    for n , c in ipairs( next.cards ) do
        state[ #state + 1 ] = { "/cards/card/" .. n , c.cls , losc.float( c.x / frameWidth ) , losc.float( c.y / frameHeight ) ,
                                losc.float( c.angle % 360 ) , c.zone , c.pile }
    end
    for _ , name in ipairs( zoneNames ) do
        state[ #state + 1 ] = { "/cards/zone/" .. addressOf( name ) .. "/count" , next.counts[ name ] }
        state[ #state + 1 ] = { "/cards/zone/" .. addressOf( name ) .. "/row" , next.rows[ name ] }
    end
    -- piles gone since the last commit: told empty
    for p = 1 , math.max( #next.piles , committed and #committed.piles or 0 ) do
        local count = 0
        for _ , c in ipairs( next.cards ) do
            count = count + ( c.pile == p and 1 or 0 )
        end
        state[ #state + 1 ] = { "/cards/pile/" .. p .. "/count" , count }
        state[ #state + 1 ] = { "/cards/pile/" .. p .. "/cards" , next.piles[ p ] or "" }
    end
    state[ #state + 1 ] = { "/cards/committed" , #next.cards }
    if next.steps and next.steps ~= stepsSent then
        out[ #out + 1 ] = { "/lseq/cmd/set_notes" , next.steps }
        stepsSent = next.steps
    end

    for _ , m in ipairs( state ) do
        out[ #out + 1 ] = m
    end
    committedMessages , committed = state , next
    send( out )
end

-- One frame's cards: committed once two frames in a row agree on a new layout (the settle gate)
local function frame( cards )
    track( cards )
    local next = layout()
    local agreed = next.key == lastKey
    lastKey = next.key
    if committed and next.key == committed.key then
        status( "ok" )
    elseif not agreed then
        status( "settling" )
    else
        commit( next )
        status( "ok" )
    end
end

local function reset()
    tracks , lastKey , committed , committedMessages , stepsSent = {} , nil , nil , {} , nil
end

local function url( path )
    return ( config.board or "" ):gsub( "/+$" , "" ) .. path
end

local function fromDetector()
    return config.source == "Card detector"
end

local function askPicture()
    if fromDetector() then
        losc.emit( "/ext/carddetect/picture" )
        return
    end
    if picturing then
        return
    end
    picturing = true
    local asked = generation
    losc.fetch( url( "/api/capture?size=vga" ) , 10000 , function( code , body )
        picturing = false
        if asked == generation and code == 200 then
            losc.showPicture( "zones" , body )
        end
    end )
end

-- The board's decks as the Deck setting's choices ("Default": the deck sent to it last)
local function listDecks()
    if fromDetector() then
        return
    end
    local asked = generation
    losc.fetch( url( "/api/decks" ) , 10000 , function( code , body )
        local answer = code == 200 and losc.json.decode( body )
        if asked ~= generation or type( answer ) ~= "table" or type( answer.decks ) ~= "table" then
            return
        end
        local choices = { "Default" }
        for _ , d in ipairs( answer.decks ) do
            if type( d ) == "table" and type( d.id ) == "string" then
                choices[ #choices + 1 ] = d.id
            end
        end
        losc.setChoices( "deck" , choices )
    end )
end

-- a result (the board's /api/result JSON) as a frame; false when it is none
local function read( result )
    if type( result ) ~= "table" or type( result.cards ) ~= "table" then
        return false
    end
    frameWidth , frameHeight = tonumber( result.width ) or 1600 , tonumber( result.height ) or 1200
    local cards = {}
    for _ , c in ipairs( result.cards ) do
        local cls = c.class ~= "?" and c.class or c.guess      -- an unsure card's best class: its confidence decides
        if cls and c.x and c.y and c.w and c.h then
            cards[ #cards + 1 ] = { cls = cls , conf = c.conf or 0 , x = c.x , y = c.y , w = c.w , h = c.h , angle = c.angle or 0 }
        end
    end
    frame( cards )
    return true
end

local function answered( asked , code , body )
    busy = false
    if asked ~= generation then
        return     -- the board changed meanwhile
    end
    if not read( code == 200 and losc.json.decode( body ) ) then
        if lastStatus ~= "no board" then
            losc.warn( code == 0 and "No board at " .. config.board or "Board says " .. code .. ": " .. body:sub( 1 , 200 ) )
        end
        lastKey = nil
        status( "no board" )
        nextAt = losc.now() + math.max( 2 , config.pause )
        return
    end
    if lastStatus == "no board" or lastStatus == nil then
        losc.log( "Board found" )
        listDecks()
    end
    nextAt = losc.now() + config.pause
end

local function apply( settings )
    config = settings
    config.pause = tonumber( config.pause ) or 0
    zones , zoneNames = {} , {}
    for name , z in pairs( type( settings.zones ) == "table" and settings.zones or {} ) do
        if type( z ) == "table" and #z == 4 then
            zones[ name ] = z
            zoneNames[ #zoneNames + 1 ] = name
        end
    end
    table.sort( zoneNames )
    local sources = { "Off" , "Whole table" }
    for _ , name in ipairs( zoneNames ) do
        sources[ #sources + 1 ] = name
    end
    losc.setChoices( "steps" , sources )
    lastKey = nil     -- what the next frames show is told again, in the new zones
end

function ext.start( settings )
    apply( settings )
    lastResultAt = losc.now()
    askPicture()
    listDecks()
end

function ext.settingsChanged( settings )
    local source , board , deck , decks = config.source , config.board , config.deck , config.decks
    apply( settings )
    if config.source ~= source or config.board ~= board or config.deck ~= deck or config.decks ~= decks then
        generation = generation + 1
        reset()
        nextAt , lastResultAt = 0 , losc.now()
        if config.source ~= source or config.board ~= board then
            picturing = false
            askPicture()
            listDecks()
        end
    end
end

function ext.tick()
    if fromDetector() then
        if losc.now() - lastResultAt > detectorSilence and lastStatus ~= "no detector" then
            losc.warn( "No results from the card detector" )
            lastKey = nil
            status( "no detector" )
        end
        return
    end
    if busy or losc.now() < nextAt then
        return
    end
    busy = true
    local asked = generation
    local path = "/api/result?decks=" .. math.floor( tonumber( config.decks ) or 1 )
    if type( config.deck ) == "string" and config.deck ~= "" and config.deck ~= "Default" then
        path = path .. "&deck=" .. config.deck
    end
    losc.fetch( url( path ) , 15000 , function( code , body ) answered( asked , code , body ) end )
end

function ext.receive( address , args )
    if address == "/result" then
        if fromDetector() then
            lastResultAt = losc.now()
            if read( losc.json.decode( args[ 1 ] or "" ) ) and lastStatus == "no detector" then
                losc.log( "Card detector found" )
            end
        end
    elseif address == "/picture" and type( args[ 1 ] ) == "string" then
        if fromDetector() and #args[ 1 ] > 0 then
            losc.showPicture( "zones" , args[ 1 ] )
        else
            askPicture()
        end
    elseif address == "/reset" then
        reset()
        losc.log( "Table forgotten" )
    elseif address == "/resend" then
        send( committedMessages )
        if committed and committed.steps then
            send( { { "/lseq/cmd/set_notes" , committed.steps } } )
        end
        if lastStatus then
            send( { { "/cards/status" , lastStatus } } )
        end
    elseif address == "/picture" then
        askPicture()
    end
end

return ext
