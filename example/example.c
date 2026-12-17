/*
 * The smallest extension, a template for new ones: emits /example/tick <n> once a second; /ext/example/reset starts
 * the count again. Its settings show each kind of control the app draws; it only logs them when they change.
 * Plain C, only include/LiminalOscExtension.h.
 */
#include <LiminalOscExtension.h>
#include <stdatomic.h>
#include <stdlib.h>

typedef struct Example
{
    const LoscHost* host;
    atomic_int count;    /* ticked on the tick thread, reset on the message thread */
} Example;

static void* create( const LoscHost* host , const char* settingsJson )
{
    ( void ) settingsJson;
    Example* self = ( Example* ) calloc( 1 , sizeof( Example ) );
    if ( self != NULL )
    {
        self->host = host;
        atomic_init( &self->count , 0 );
    }
    return self;
}

static void destroy( void* self )
{
    free( self );
}

static void settingsChanged( void* self , const char* settingsJson )
{
    Example* e = ( Example* ) self;
    e->host->log( e->host->context , loscLogInfo , settingsJson );
}

static void receive( void* self , const LoscMessage* message )
{
    Example* e = ( Example* ) self;
    const char* reset = "/reset";
    const char* a = message->address;
    while ( *a != 0 && *a == *reset )
    {
        a++;
        reset++;
    }
    if ( *a == 0 && *reset == 0 )
    {
        atomic_store( &e->count , 0 );
        e->host->log( e->host->context , loscLogInfo , "Count reset" );
    }
}

static void tick( void* self )
{
    Example* e = ( Example* ) self;
    LoscArg arg = { 0 };
    arg.type = 'i';
    arg.i = atomic_fetch_add( &e->count , 1 );
    const LoscMessage message = { "/example/tick" , &arg , 1 };
    e->host->emit( e->host->context , &message );
}

static const char schema[] =
    "["
    "{ \"id\": \"label\", \"name\": \"Label\", \"type\": \"text\", \"default\": \"tick\" },"
    "{ \"id\": \"step\", \"name\": \"Step\", \"type\": \"number\", \"min\": 1, \"max\": 10, \"default\": 1 },"
    "{ \"id\": \"loud\", \"name\": \"Loud\", \"type\": \"toggle\", \"default\": false },"
    "{ \"id\": \"mode\", \"name\": \"Mode\", \"type\": \"choice\", \"choices\": [\"Up\", \"Down\"] },"
    "{ \"id\": \"zones\", \"name\": \"Zones\", \"type\": \"regions\" }"
    "]";

static const LoscExtension extension = {
    LOSC_ABI_VERSION ,
    "example" ,
    "Example" ,
    schema ,
    1000 ,
    create ,
    destroy ,
    settingsChanged ,
    receive ,
    tick
};

LOSC_EXPORT const LoscExtension* loscEntry( void )
{
    return &extension;
}
