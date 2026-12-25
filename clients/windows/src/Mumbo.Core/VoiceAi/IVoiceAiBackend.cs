namespace Mumbo.Core.VoiceAi;

/// <summary>
/// Platform-agnostic backend contract for on-demand voice model management,
/// local-only voiceprint enrollment, and Voice AI 3A runtime status/telemetry.
/// </summary>
public interface IVoiceAiBackend
{
    /// <summary>Returns the currently loaded model catalog entries.</summary>
    IReadOnlyList<VoiceModelEntry> GetAvailableModels();

    /// <summary>Returns download states for all known models.</summary>
    IReadOnlyList<VoiceModelDownloadState> GetDownloadStates();

    /// <summary>Returns the current download state for a specific model ID.</summary>
    VoiceModelDownloadState GetDownloadState(string modelId);

    /// <summary>Downloads and verifies a model artifact, reporting progress updates.</summary>
    Task<VoiceModelDownloadState> StartDownloadAsync(
        string modelId,
        IProgress<VoiceModelDownloadState>? progress = null,
        CancellationToken cancellationToken = default);

    /// <summary>Cancels an in-flight model download, returning <see langword="true"/> if cancelled.</summary>
    bool CancelDownload(string modelId);

    /// <summary>Deletes a cached on-demand model artifact, returning <see langword="true"/> if removed.</summary>
    bool DeleteModel(string modelId);

    /// <summary>Returns strictly redacted local voiceprint enrollment metadata.</summary>
    VoiceprintStatus GetVoiceprintStatus();

    /// <summary>Begins a local 5–10 s voiceprint enrollment session.</summary>
    VoiceprintStatus StartEnrollment();

    /// <summary>Pushes a 48 kHz mono normalized PCM frame into the active enrollment session and discards it immediately.</summary>
    VoiceprintStatus PushEnrollmentFrame(ReadOnlySpan<float> pcm48kMono, float snrDb, bool isClipped);

    /// <summary>Finalizes enrollment if 5–10 s of audio have been captured.</summary>
    VoiceprintStatus FinalizeEnrollment();

    /// <summary>Cancels an active enrollment session without uploading or persisting raw audio.</summary>
    VoiceprintStatus CancelEnrollment();

    /// <summary>Deletes the local voiceprint metadata/embedding immediately.</summary>
    VoiceprintStatus DeleteVoiceprint();

    /// <summary>Applies the resolved effective processing tier and Post-VAD AGC flag to the backend.</summary>
    void ApplyEffectiveConfiguration(
        VoiceEnhancementTier activeTier,
        bool postVadAgcEnabled,
        VoiceAiFallbackReason fallbackReason);

    /// <summary>Returns the latest redacted backend telemetry snapshot.</summary>
    VoiceAiTelemetrySnapshot GetTelemetry();

    /// <summary>Records a single hop's RTF and target-speech probability telemetry.</summary>
    void RecordTelemetry(VoiceAiTelemetrySnapshot telemetry);
}
