/* A stereo float audio stream through VLC's own audio-output modules, for effect sounds while VLC is paused
 * (adv/fxout.zig). A paused VLC pauses the input's audio output; this creates a second, independent
 * audio_output_t on its own input_resource and drives the output module's start/play/stop callbacks directly. */

#ifdef _WIN32
# include "win32_fixups.h" /* must precede the VLC headers */
#endif
#include <vlc_common.h>
#include <vlc_aout.h>
#include <vlc_input.h>
#include <vlc_block.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void (*hddvd_fx_fill_t)(void *ctx, float *out, unsigned frames, unsigned channels);

typedef struct hddvd_fx hddvd_fx;

struct hddvd_fx {
    input_resource_t *resource;
    audio_output_t *aout;
    audio_sample_format_t fmt;
    hddvd_fx_fill_t fill;
    void *ctx;
    float *mixbuf;
    unsigned frames;
    vlc_thread_t thread;
    atomic_bool stop;
    bool started;
    char error[256];
};

void hddvd_fx_close(hddvd_fx *fx);

static void ReportVolume(audio_output_t *aout, float volume) { (void)aout; (void)volume; }
static void ReportMute(audio_output_t *aout, bool mute) { (void)aout; (void)mute; }
static void ReportPolicy(audio_output_t *aout, bool cork) { (void)aout; (void)cork; }
static void ReportDevice(audio_output_t *aout, const char *device) { (void)aout; (void)device; }
static int RequestGain(audio_output_t *aout, float gain) { (void)aout; (void)gain; return 0; }
static void RequestRestart(audio_output_t *aout, unsigned mode) { (void)aout; (void)mode; }

static void setError(hddvd_fx *fx, const char *msg)
{
    snprintf(fx->error, sizeof (fx->error), "%s", msg);
}

static void ConvertToFormat(const hddvd_fx *fx, block_t *block, const float *samples)
{
    const unsigned total = fx->frames * fx->fmt.i_channels;

    if (fx->fmt.i_format == VLC_CODEC_FL32)
    {
        memcpy(block->p_buffer, samples, (size_t)total * sizeof (float));
    }
    else if (fx->fmt.i_format == VLC_CODEC_S16N)
    {
        int16_t *dst = (int16_t *)block->p_buffer;
        for (unsigned i = 0; i < total; i++)
        {
            float v = samples[i];
            if (v > 1.f) v = 1.f;
            else if (v < -1.f) v = -1.f;
            dst[i] = (int16_t)(v * 32767.f);
        }
    }
    else if (fx->fmt.i_format == VLC_CODEC_S32N)
    {
        int32_t *dst = (int32_t *)block->p_buffer;
        for (unsigned i = 0; i < total; i++)
        {
            float v = samples[i];
            if (v > 1.f) v = 1.f;
            else if (v < -1.f) v = -1.f;
            dst[i] = (int32_t)((double)v * 2147483647.0);
        }
    }
}

static void *FeedLoop(void *data)
{
    hddvd_fx *fx = data;
    const vlc_tick_t chunk_us = (vlc_tick_t)fx->frames * CLOCK_FREQ / fx->fmt.i_rate;
    const vlc_tick_t target = VLC_TICK_FROM_MS(35);
    const bool have_time = fx->aout->time_get != NULL;

    while (!atomic_load(&fx->stop))
    {
        bool paced = false;
        if (have_time)
        {
            vlc_tick_t delay;
            if (fx->aout->time_get(fx->aout, &delay) == 0)
            {
                if (delay > target)
                {
                    msleep(VLC_TICK_FROM_MS(3));
                    continue;
                }
                paced = true;
            }
        }

        const size_t bytes = (size_t)fx->frames * fx->fmt.i_bytes_per_frame;
        block_t *block = block_Alloc(bytes);
        if (block == NULL)
        {
            msleep(VLC_TICK_FROM_MS(5));
            continue;
        }

        fx->fill(fx->ctx, fx->mixbuf, fx->frames, fx->fmt.i_channels);
        ConvertToFormat(fx, block, fx->mixbuf);

        const vlc_tick_t now = mdate();
        block->i_nb_samples = fx->frames;
        block->i_pts = now;
        block->i_dts = now;
        block->i_length = chunk_us;
        fx->aout->play(fx->aout, block);

        if (!paced)
            msleep(VLC_TICK_FROM_MS(5));
    }
    return NULL;
}

hddvd_fx *hddvd_fx_new(void *parent)
{
    if (parent == NULL)
        return NULL;
    hddvd_fx *fx = calloc(1, sizeof (*fx));
    if (fx == NULL)
        return NULL;
    atomic_init(&fx->stop, false);

    fx->resource = input_resource_New((vlc_object_t *)parent);
    if (fx->resource == NULL)
    {
        free(fx);
        return NULL;
    }
    fx->aout = input_resource_GetAout(fx->resource);
    if (fx->aout == NULL)
    {
        setError(fx, "VLC could not create an audio output");
        input_resource_Release(fx->resource);
        free(fx);
        return NULL;
    }

    /* We drive the module directly without aout_DecNew/aout_OutputNew, so do not let its reports or
     * gain/restart requests reach the core (there is no decoder/volume owner attached). */
    fx->aout->event.volume_report = ReportVolume;
    fx->aout->event.mute_report = ReportMute;
    fx->aout->event.policy_report = ReportPolicy;
    fx->aout->event.device_report = ReportDevice;
    fx->aout->event.gain_request = RequestGain;
    fx->aout->event.restart_request = RequestRestart;
    return fx;
}

void hddvd_fx_delete(hddvd_fx *fx)
{
    if (fx == NULL)
        return;
    if (fx->started)
        hddvd_fx_close(fx);
    input_resource_Release(fx->resource);
    free(fx);
}

/* Opens and starts a stereo stream on the device with ID `device_id` (empty: the default output), calling
 * `fill` for every 10 ms chunk. Returns the sample rate of the stream, or 0 (see hddvd_fx_error). */
unsigned hddvd_fx_open(hddvd_fx *fx, const char *device_id, unsigned channels, hddvd_fx_fill_t fill, void *ctx)
{
    if (fx->started)
        hddvd_fx_close(fx);
    if (channels != 2)
    {
        setError(fx, "only stereo effect sounds are supported");
        return 0;
    }
    fx->fill = fill;
    fx->ctx = ctx;

    if (device_id != NULL && device_id[0] != '\0' && fx->aout->device_select != NULL)
    {
        if (fx->aout->device_select(fx->aout, device_id) != 0)
        {
            setError(fx, "cannot select VLC's audio output device");
            return 0;
        }
    }

    audio_sample_format_t fmt;
    memset(&fmt, 0, sizeof (fmt));
    fmt.i_format = VLC_CODEC_FL32;
    fmt.i_rate = 48000;
    fmt.channel_type = AUDIO_CHANNEL_TYPE_BITMAP;
    fmt.i_physical_channels = AOUT_CHANS_STEREO;
    fmt.i_chan_mode = 0;
    fmt.i_channels = 2;
    aout_FormatPrepare(&fmt);

    if (fx->aout->start(fx->aout, &fmt) != VLC_SUCCESS)
    {
        setError(fx, "VLC's audio output could not start");
        return 0;
    }
    if (fmt.i_bytes_per_frame == 0 || fmt.i_frame_length == 0)
        aout_FormatPrepare(&fmt);
    fx->fmt = fmt;

    if (fx->fmt.i_rate == 0 || fx->fmt.i_channels != 2 || fx->fmt.i_bytes_per_frame == 0)
    {
        setError(fx, "VLC's audio output chose an unsupported format");
        if (fx->aout->stop != NULL)
            fx->aout->stop(fx->aout);
        return 0;
    }
    if (fx->fmt.i_format != VLC_CODEC_FL32 && fx->fmt.i_format != VLC_CODEC_S16N &&
        fx->fmt.i_format != VLC_CODEC_S32N)
    {
        setError(fx, "VLC's audio output chose an unsupported sample format");
        if (fx->aout->stop != NULL)
            fx->aout->stop(fx->aout);
        return 0;
    }

    fx->frames = fx->fmt.i_rate / 100; /* 10 ms */
    if (fx->frames == 0)
        fx->frames = 1;
    fx->mixbuf = malloc((size_t)fx->frames * fx->fmt.i_channels * sizeof (float));
    if (fx->mixbuf == NULL)
    {
        setError(fx, "out of memory");
        if (fx->aout->stop != NULL)
            fx->aout->stop(fx->aout);
        return 0;
    }

    /* VLC's volume/mute is applied to the samples by fxout.zig; keep the module's own volume nominal. */
    if (fx->aout->mute_set != NULL)
        fx->aout->mute_set(fx->aout, false);
    if (fx->aout->volume_set != NULL)
        fx->aout->volume_set(fx->aout, 1.0f);

    fx->started = true;
    atomic_store(&fx->stop, false);
    if (vlc_clone(&fx->thread, FeedLoop, fx, VLC_THREAD_PRIORITY_AUDIO) != 0)
    {
        setError(fx, "cannot create the effect audio thread");
        free(fx->mixbuf);
        fx->mixbuf = NULL;
        if (fx->aout->stop != NULL)
            fx->aout->stop(fx->aout);
        fx->started = false;
        return 0;
    }
    return fx->fmt.i_rate;
}

void hddvd_fx_close(hddvd_fx *fx)
{
    if (!fx->started)
        return;
    atomic_store(&fx->stop, true);
    vlc_join(fx->thread, NULL);
    if (fx->aout->stop != NULL)
        fx->aout->stop(fx->aout);
    free(fx->mixbuf);
    fx->mixbuf = NULL;
    fx->started = false;
}

const char *hddvd_fx_error(hddvd_fx *fx)
{
    return fx->error;
}
