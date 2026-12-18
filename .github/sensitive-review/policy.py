"""Conservative path rules plus changed-line signals for shared code."""
API = "Public API responses"
MANIFEST = "Encoding manifest.json"
ENCODING = "Encoding and renditions"

PATHS = {
    "Migrations": r"^priv(?:$|/(?:repo|clickhouse_repo)(?:$|/migrations(?:/|$)))",
    API: (r"^lib/(?:mave_core_web/(?:api/|controllers/(?:api/|error_json|fallback_controller)|"
          r"playback_stream|plugs/|router\.|endpoint\.)|mave_core/(?:public_api|analytics|assets|audio_description|"
          r"cli_authorizations|collections|embed|playback|spaces|usage_limits|legacy_short_uuid|"
          r"workers/image_processor|media/content_type|ecto/|metrics/|public_http_url|transcription/|languages))|^test/.*/(?:controllers/api/|public_api)"),
    MANIFEST: (r"^lib/(?:mave_core/(?:embeds|assets|flow\.ex|flow/(?:manifest|steps/manifest|step_registry)|"
               r"media/(?:manifest|storage)|playback/|public_api|workers/image_processor|spaces/space\.)|"
               r"mave_core_web/controllers/api/legacy_embed|mix/tasks/flow\.manifest)|(?:^|/)manifest(?:\.json|_builder|_publisher|_build_step|_parity)"),
    ENCODING: (r"^lib/(?:mave_core/(?:flow[./]|media/|assets|audio_description|encoding_booster|gpu_encoding|"
               r"flame_|uploads|transcription/|embeds/pending_media|workers/(?:flow_|image_processor|"
               r"description_audio|subtitle_|flame_|timecode_))|mix/tasks/flow\.)|"
               r"^lib/mave_core_web/(?:controllers/api/encoding_booster|channels/upload_channel)|^deploy/(?:encoding-booster/|yamnet)|^priv/yamnet|^Dockerfile|"
               r"(?:^|/)(?:rendition|transcode|encoding_booster|gpu_encoding|ffmpeg|media_transcode)"),
}

SIGNALS = {
    API: r"PublicApi|SettingsSerializer\.public_embed_id|(?:send_resp|put_status|json|render_error)\s*\(|/api/v1/",
    MANIFEST: r"manifest\.json|Manifest(?:Builder|Publisher|BuildStep)|Media\.Manifest|SettingsSerializer\.manifest_",
    ENCODING: (r"ffmpeg|ffprobe|rendition|transcod|EncodingBooster|encoding_booster|encoding_profile|"
               r"bitrate|hls_|\.m3u8|MaveCore\.Flow\b|ManifestBuildStep"),
}
