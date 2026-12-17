/*
 * Card detector: the card detector board's detector (ESP32_CAM_CARD_DETECTOR, its lib/) run on this computer, on
 * pictures from any camera that serves JPEG snapshots (the board's /api/capture too), with a trained deck picked from
 * a decks folder (the board repo's work/: a folder per deck, profile.json and model.cdm in it; one deck's folder
 * gives the decks beside it; none set: the work/ of the board's repo built with this). Each frame's cards go to <Send to>/result as the board's /api/result
 * JSON (the ESP32 card table takes them from /ext/esp32cardtable/result), the picture to <Send to>/picture on the
 * first frame and when /ext/carddetect/picture asks. The camera's tilt and the card size are kept in the settings
 * ("kept"), as the board keeps them in flash.
 */
#include <LiminalOscExtension.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <future>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include "cJSON.h"
#include "detector.h"
#include "find.h"

namespace
{
const float sizeChange = 0.03f;     // the card size is stored again when it changed this much
const double rescanEvery = 5;       // seconds between looks for decks trained since
const char noDeck[] = "None";

struct Config
{
    std::string picture , decksFolder , deck , sendTo;
    int decks = 1;
    float fov = 66;
    double pause = 0;
};

struct LoadedDeck
{
    std::vector<uint8_t> model;      // read in place by deck
    detect::Deck deck;
};

struct CardDetect
{
    const LoscHost* host = nullptr;
    detect::Detector detector { 66 };      // in the fetch callback only, one at a time (busy)
    std::atomic<bool> busy { false };

    std::mutex lock;                // the rest: the message thread, the tick and the fetch callbacks
    Config config;
    std::shared_ptr<LoadedDeck> deck;
    int generation = 0;             // the picture's camera or the deck changed: an older answer is dropped
    bool forget = false;            // another camera: its tilt and card size are worked out again
    double nextAt = 0;
    bool wantPicture = true;
    std::vector<uint8_t> lastPicture;
    std::vector<std::string> deckNames;     // as last given to the Deck setting
    double rescanAt = 0;
    std::filesystem::file_time_type deckStamp;     // the chosen deck's files when last loaded: trained again since
    detect::Kept stored;            // the kept values as last stored in the settings
    bool failing = false;           // a failure is logged once until a frame is read again
};

double now()
{
    return std::chrono::duration<double>( std::chrono::steady_clock::now().time_since_epoch() ).count();
}

void log( CardDetect& c , int level , const std::string& text )
{
    c.host->log( c.host->context , level , text.c_str() );
}

double number( const cJSON* json , const char* key , double fallback )
{
    const cJSON* item = cJSON_GetObjectItem( json , key );
    return cJSON_IsNumber( item ) ? item->valuedouble : fallback;
}

std::string text( const cJSON* json , const char* key )
{
    const cJSON* item = cJSON_GetObjectItem( json , key );
    return cJSON_IsString( item ) ? item->valuestring : "";
}

Config parse( const cJSON* json )
{
    Config config;
    config.picture = text( json , "picture" );
    config.decksFolder = text( json , "decksFolder" );
    config.deck = text( json , "deck" );
    config.sendTo = text( json , "sendTo" );
    while ( !config.sendTo.empty() && config.sendTo.back() == '/' )
    {
        config.sendTo.pop_back();
    }
    config.decks = (int) number( json , "decks" , 1 );
    config.fov = (float) number( json , "fov" , 66 );
    config.pause = number( json , "pause" , 0 );
    return config;
}

std::vector<uint8_t> slurp( const std::string& path )
{
    std::ifstream file( path , std::ios::binary );
    return { std::istreambuf_iterator<char>( file ) , std::istreambuf_iterator<char>() };
}

namespace fs = std::filesystem;

bool isDeck( const fs::path& folder )
{
    std::error_code e;
    return fs::is_regular_file( folder / "profile.json" , e ) && fs::is_regular_file( folder / "model.cdm" , e );
}

// where the decks are: the folder; its parent when it is one deck (the decks trained beside it); none set: the
// trainer's work folder of the board's repo this was built from
fs::path decksRoot( const std::string& folder )
{
    if ( folder.empty() )
    {
#ifdef CARDDETECT_WORK
        return fs::u8path( CARDDETECT_WORK );
#else
        return {};
#endif
    }
    const fs::path path = fs::u8path( folder );
    return isDeck( path ) && path.has_parent_path() ? path.parent_path() : path;
}

// the decks in a folder, by their folder's name, sorted
std::vector<std::string> decksIn( const std::string& folder )
{
    std::vector<std::string> names;
    const fs::path root = decksRoot( folder );
    std::error_code e;
    for ( fs::directory_iterator it( root , e ) , end; !root.empty() && !e && it != end; it.increment( e ) )
    {
        if ( it->is_directory( e ) && isDeck( it->path() ) )
        {
            names.push_back( it->path().filename().u8string() );
        }
    }
    std::sort( names.begin() , names.end() );
    return names;
}

// the chosen deck's folder; a full path as the Deck (older settings) is taken as it is
std::string deckFolder( const Config& config )
{
    if ( config.deck.empty() || config.deck == noDeck )
    {
        return {};
    }
    const fs::path deck = fs::u8path( config.deck );
    if ( deck.has_parent_path() )
    {
        return config.deck;
    }
    return ( decksRoot( config.decksFolder ) / deck ).u8string();
}

// the Deck setting's choices from the decks folder, when they changed
void listDecks( CardDetect& c , const Config& config )
{
    std::vector<std::string> names = decksIn( config.decksFolder );
    names.insert( names.begin() , noDeck );
    if ( names == c.deckNames )
    {
        return;
    }
    c.deckNames = names;
    cJSON* list = cJSON_CreateArray();
    for ( const std::string& n : names )
    {
        cJSON_AddItemToArray( list , cJSON_CreateString( n.c_str() ) );
    }
    char* json = cJSON_PrintUnformatted( list );
    c.host->setChoices( c.host->context , "deck" , json );
    cJSON_free( json );
    cJSON_Delete( list );
}

// when a deck's files were last written; none: the earliest
fs::file_time_type stampOf( const std::string& folder )
{
    std::error_code e;
    fs::file_time_type stamp = fs::file_time_type::min();     // not {}: the clock's epoch may be in the future
    for ( const char* name : { "profile.json" , "model.cdm" } )
    {
        const fs::file_time_type t = fs::last_write_time( fs::u8path( folder ) / name , e );
        stamp = e ? stamp : std::max( stamp , t );
    }
    return stamp;
}

// the trained deck in a folder; null (and logged) when it is none
std::shared_ptr<LoadedDeck> loadDeck( CardDetect& c , const std::string& folder )
{
    if ( folder.empty() )
    {
        log( c , loscLogInfo , "No deck: the picture alone" );
        return nullptr;
    }
    std::vector<uint8_t> profile = slurp( folder + "/profile.json" );
    auto loaded = std::make_shared<LoadedDeck>();
    loaded->model = slurp( folder + "/model.cdm" );
    profile.push_back( 0 );
    if ( !loaded->deck.load( (const char*) profile.data() , loaded->model.data() , loaded->model.size() ) )
    {
        log( c , loscLogWarning , "No trained deck in " + folder );
        return nullptr;
    }
    loaded->deck.fov = 0;       // the lens setting tells this camera's, not the deck's
    log( c , loscLogInfo , "Deck: " + std::to_string( loaded->deck.classes.size() - 1 ) + " cards" );
    return loaded;
}

detect::Kept keptOf( const cJSON* json )
{
    detect::Kept kept;
    const cJSON* k = cJSON_GetObjectItem( json , "kept" );
    if ( cJSON_IsObject( k ) )
    {
        kept.card_w = (float) number( k , "cardW" , 0 );
        kept.card_h = (float) number( k , "cardH" , 0 );
        kept.tilt = (float) number( k , "tilt" , -1 );
        kept.towards = (float) number( k , "towards" , 0 );
        kept.fov = (float) number( k , "fov" , 0 );
    }
    return kept;
}

// a known level of what is kept, null when none
const cards::Level* levelOf( const detect::Kept& kept , cards::Level& level )
{
    level.tilt = kept.tilt;
    level.towards = kept.towards;
    level.fov = kept.fov;
    return kept.tilt >= 0 ? &level : nullptr;
}

// whether the camera's tilt or the card size changed enough to be stored again
bool keptChanged( const detect::Kept& was , const detect::Kept& is )
{
    cards::Level a , b;
    const bool same = std::fabs( was.fov - is.fov ) < 0.01f && cards::same_view( levelOf( was , a ) , levelOf( is , b ) )
                      && ( is.card_h <= 0 || ( was.card_h > 0 && std::fabs( is.card_h / was.card_h - 1 ) < sizeChange ) );
    return !same;
}

void store( CardDetect& c , const detect::Kept& kept )
{
    cJSON* changed = cJSON_CreateObject();
    cJSON* k = cJSON_AddObjectToObject( changed , "kept" );
    cJSON_AddNumberToObject( k , "cardW" , kept.card_w );
    cJSON_AddNumberToObject( k , "cardH" , kept.card_h );
    cJSON_AddNumberToObject( k , "tilt" , kept.tilt );
    cJSON_AddNumberToObject( k , "towards" , kept.towards );
    cJSON_AddNumberToObject( k , "fov" , kept.fov );
    char* json = cJSON_PrintUnformatted( changed );
    c.host->storeSettings( c.host->context , json );
    cJSON_free( json );
    cJSON_Delete( changed );
}

void emitPicture( CardDetect& c , const std::string& address , const std::vector<uint8_t>& jpeg )
{
    LoscArg arg = {};
    arg.type = 'b';
    arg.data = jpeg.data();
    arg.size = (int32_t) jpeg.size();
    const LoscMessage message = { address.c_str() , &arg , 1 };
    c.host->emit( c.host->context , &message );
}

// both jobs at once: the finder's halves, a card's two corners
void bothAtOnce( const std::function<void()>& first , const std::function<void()>& second )
{
    auto other = std::async( std::launch::async , second );
    first();
    other.get();
}

struct Asked
{
    CardDetect* c;
    int generation;
};

void answered( void* user , int32_t status , const void* body , int32_t size )
{
    std::unique_ptr<Asked> asked( static_cast<Asked*>( user ) );
    CardDetect& c = *asked->c;
    std::unique_lock<std::mutex> guard( c.lock );
    if ( asked->generation != c.generation )
    {
        c.busy = false;
        return;
    }
    const Config config = c.config;
    std::shared_ptr<LoadedDeck> deck = c.deck;
    const bool forget = c.forget && deck;     // kept for the first frame read
    c.forget = c.forget && !deck;
    guard.unlock();

    detect::Gray gray;
    std::string result;
    std::string problem;
    if ( status != 200 )
    {
        problem = status == 0 ? "No picture from " + config.picture : "Camera says " + std::to_string( status );
    }
    else if ( !deck )
    {
        // no deck: the picture alone, for drawing zones
    }
    else if ( !detect::decode( static_cast<const uint8_t*>( body ) , (size_t) size , gray ) )
    {
        problem = "Not a JPEG picture";
    }
    else
    {
        c.detector.default_fov = config.fov;
        if ( forget )
        {
            c.detector.restore( detect::Kept() );
        }
        if ( !c.detector.run( gray , deck->deck , config.decks , 0 , result ) )
        {
            problem = "No memory";
        }
    }

    guard.lock();
    if ( !problem.empty() )
    {
        if ( !c.failing )
        {
            log( c , loscLogWarning , problem );
        }
        c.failing = true;
        c.nextAt = now() + std::max( 2.0 , config.pause );
        c.busy = false;
        return;
    }
    if ( c.failing )
    {
        log( c , loscLogInfo , "Reading cards" );
    }
    c.failing = false;
    c.lastPicture.assign( static_cast<const uint8_t*>( body ) , static_cast<const uint8_t*>( body ) + size );
    const bool picture = c.wantPicture;
    c.wantPicture = false;
    const detect::Kept kept = c.detector.kept();
    const bool changed = keptChanged( c.stored , kept );
    if ( changed )
    {
        c.stored = kept;
    }
    c.nextAt = now() + config.pause;
    guard.unlock();

    if ( deck )
    {
        LoscArg arg = {};
        arg.type = 's';
        arg.s = result.c_str();
        const std::string address = config.sendTo + "/result";
        const LoscMessage message = { address.c_str() , &arg , 1 };
        c.host->emit( c.host->context , &message );
    }
    if ( picture )
    {
        emitPicture( c , config.sendTo + "/picture" , c.lastPicture );
    }
    if ( changed )
    {
        store( c , kept );
    }
    c.busy = false;
}

void* create( const LoscHost* host , const char* settingsJson )
{
    cards::set_pair_runner( bothAtOnce );
    auto* c = new CardDetect();
    c->host = host;
    cJSON* json = cJSON_Parse( settingsJson );
    c->config = parse( json );
    c->stored = keptOf( json );
    cJSON_Delete( json );
    c->detector.default_fov = c->config.fov;
    c->detector.restore( c->stored );
    const fs::path older = fs::u8path( c->config.deck );
    if ( older.has_parent_path() && c->config.decksFolder.empty() )
    {
        // an older setting, the deck's own folder: its parent as the decks folder, the deck by name
        c->config.decksFolder = older.parent_path().u8string();
        c->config.deck = older.filename().u8string();
        cJSON* changed = cJSON_CreateObject();
        cJSON_AddStringToObject( changed , "decksFolder" , c->config.decksFolder.c_str() );
        cJSON_AddStringToObject( changed , "deck" , c->config.deck.c_str() );
        char* text = cJSON_PrintUnformatted( changed );
        host->storeSettings( host->context , text );
        cJSON_free( text );
        cJSON_Delete( changed );
    }
    listDecks( *c , c->config );
    c->rescanAt = now() + rescanEvery;
    c->deckStamp = stampOf( deckFolder( c->config ) );
    c->deck = loadDeck( *c , deckFolder( c->config ) );
    return c;
}

void destroy( void* self )
{
    delete static_cast<CardDetect*>( self );
}

void settingsChanged( void* self , const char* settingsJson )
{
    CardDetect& c = *static_cast<CardDetect*>( self );
    cJSON* json = cJSON_Parse( settingsJson );
    const Config config = parse( json );
    cJSON_Delete( json );
    std::lock_guard<std::mutex> guard( c.lock );
    const Config was = c.config;
    c.config = config;
    if ( config.picture != was.picture )
    {
        c.generation++;
        c.forget = true;
        c.wantPicture = true;
        c.lastPicture.clear();
        c.failing = false;
        c.nextAt = 0;
    }
    if ( config.decksFolder != was.decksFolder )
    {
        listDecks( c , config );
    }
    if ( deckFolder( config ) != deckFolder( was ) )
    {
        c.generation++;
        c.deckStamp = stampOf( deckFolder( config ) );
        c.deck = loadDeck( c , deckFolder( config ) );
        c.nextAt = 0;
    }
}

void receive( void* self , const LoscMessage* message )
{
    CardDetect& c = *static_cast<CardDetect*>( self );
    if ( std::strcmp( message->address , "/picture" ) != 0 )
    {
        return;
    }
    std::unique_lock<std::mutex> guard( c.lock );
    if ( c.lastPicture.empty() || !c.deck )     // without a deck no frames are read: a new picture is fetched
    {
        c.wantPicture = true;
        return;
    }
    const std::vector<uint8_t> picture = c.lastPicture;
    const std::string address = c.config.sendTo + "/picture";
    guard.unlock();
    emitPicture( c , address , picture );
}

void tick( void* self )
{
    CardDetect& c = *static_cast<CardDetect*>( self );
    std::unique_lock<std::mutex> guard( c.lock );
    if ( now() >= c.rescanAt )
    {
        listDecks( c , c.config );
        c.rescanAt = now() + rescanEvery;
        // the chosen deck trained again: taken once it reads (a deck half written is tried again when written)
        const std::string folder = deckFolder( c.config );
        if ( !folder.empty() && stampOf( folder ) != c.deckStamp )
        {
            c.deckStamp = stampOf( folder );
            if ( std::shared_ptr<LoadedDeck> fresh = loadDeck( c , folder ) )
            {
                c.deck = fresh;
                c.generation++;
                c.nextAt = 0;
            }
        }
    }
    if ( c.busy || ( !c.deck && !c.wantPicture ) || c.config.picture.empty() || now() < c.nextAt )
    {
        return;
    }
    c.busy = true;
    const std::string url = c.config.picture;
    auto* asked = new Asked { &c , c.generation };
    guard.unlock();
    c.host->fetch( c.host->context , url.c_str() , 10000 , answered , asked );
}

const char schema[] =
    "["
    "{ \"id\": \"picture\", \"name\": \"Camera picture\", \"type\": \"text\", \"default\": \"http://cards.local/api/capture?size=uxga\" },"
    "{ \"id\": \"decksFolder\", \"name\": \"Decks folder\", \"type\": \"folder\", \"default\": \"\" },"
    "{ \"id\": \"deck\", \"name\": \"Deck\", \"type\": \"choice\", \"choices\": [\"None\"], \"default\": \"None\", \"open\": true },"
    "{ \"id\": \"decks\", \"name\": \"Decks in play\", \"type\": \"number\", \"min\": 1, \"max\": 8, \"default\": 1 },"
    "{ \"id\": \"fov\", \"name\": \"Lens angle\", \"type\": \"number\", \"min\": 10, \"max\": 170, \"default\": 66 },"
    "{ \"id\": \"pause\", \"name\": \"Pause between frames\", \"type\": \"number\", \"min\": 0, \"max\": 60, \"default\": 0 },"
    "{ \"id\": \"sendTo\", \"name\": \"Send to\", \"type\": \"text\", \"default\": \"/ext/esp32cardtable\" }"
    "]";

const LoscExtension extension = {
    LOSC_ABI_VERSION ,
    "carddetect" ,
    "Card detector" ,
    schema ,
    50 ,
    create ,
    destroy ,
    settingsChanged ,
    receive ,
    tick
};
}

extern "C" LOSC_EXPORT const LoscExtension* loscEntry( void )
{
    return &extension;
}
