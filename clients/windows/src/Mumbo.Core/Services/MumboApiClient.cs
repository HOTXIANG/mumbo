using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Exception raised when the Mumbo control plane returns a non-success HTTP response.
/// </summary>
public sealed class MumboApiException : Exception
{
    public MumboApiException(
        HttpStatusCode statusCode,
        string code,
        string message,
        TimeSpan? retryAfter = null)
        : base($"Mumbo API error ({(int)statusCode} {code}): {message}")
    {
        StatusCode = statusCode;
        ErrorCode = code;
        RetryAfter = retryAfter;
    }

    public HttpStatusCode StatusCode { get; }

    public string ErrorCode { get; }

    /// <summary>Optional server-requested retry delay parsed from the HTTP <c>Retry-After</c> header.</summary>
    public TimeSpan? RetryAfter { get; }

    public bool IsAttachmentExpired => StatusCode == HttpStatusCode.Gone;

    public bool IsVersionConflict =>
        StatusCode == HttpStatusCode.Conflict
        && string.Equals(ErrorCode, "version_conflict", StringComparison.OrdinalIgnoreCase);

    public bool IsStreamNotSplit =>
        StatusCode == HttpStatusCode.Conflict
        && string.Equals(ErrorCode, "stream_not_split", StringComparison.OrdinalIgnoreCase);

    public bool IsE2eeLiveSplitForbidden =>
        StatusCode == HttpStatusCode.Conflict
        && string.Equals(ErrorCode, "e2ee_live_split_forbidden", StringComparison.OrdinalIgnoreCase);

    public bool IsE2eeMixForbidden =>
        StatusCode == HttpStatusCode.Conflict
        && string.Equals(ErrorCode, "e2ee_mix_forbidden", StringComparison.OrdinalIgnoreCase);

    public bool IsAudioMixUnsupported =>
        StatusCode == HttpStatusCode.NotImplemented
        || (StatusCode == HttpStatusCode.NotFound
            && !string.Equals(ErrorCode, "channel_not_found", StringComparison.OrdinalIgnoreCase)
            && !string.Equals(ErrorCode, "node_not_found", StringComparison.OrdinalIgnoreCase));

    public bool IsDirectMessageAccountRequired =>
        StatusCode == HttpStatusCode.Forbidden
        && string.Equals(ErrorCode, "account_required", StringComparison.OrdinalIgnoreCase);

    public bool IsNotFound => StatusCode == HttpStatusCode.NotFound;
}

/// <summary>
/// Typed HTTP client for the Mumbo control plane defined in <c>protocol/openapi.yaml</c>.
/// </summary>
public sealed class MumboApiClient
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private static readonly TimeSpan DefaultPrewarmTimeout = TimeSpan.FromSeconds(2);

    private readonly HttpClient _httpClient;
    private readonly Uri _baseUri;
    private ServerTimingMetrics _lastJoinTokenServerTiming = ServerTimingMetrics.Empty;

    public MumboApiClient(string baseUrl, HttpClient? httpClient = null)
    {
        if (!Uri.TryCreate(NormalizeBaseUrl(baseUrl), UriKind.Absolute, out Uri? uri)
            || (uri.Scheme != Uri.UriSchemeHttp && uri.Scheme != Uri.UriSchemeHttps))
        {
            throw new ArgumentException("Base URL must be a valid http:// or https:// URI.", nameof(baseUrl));
        }

        _baseUri = uri;
        _httpClient = httpClient ?? new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
    }

    public Uri BaseUri => _baseUri;

    /// <summary>
    /// Parsed numeric <c>Server-Timing</c> durations from the most recent join-token request.
    /// Contains millisecond floats only; never raw headers, tokens, or identities.
    /// </summary>
    public ServerTimingMetrics LastJoinTokenServerTiming => Volatile.Read(ref _lastJoinTokenServerTiming);

    public async Task<HealthResponse> GetHealthAsync(CancellationToken cancellationToken = default)
    {
        using HttpResponseMessage response = await _httpClient.GetAsync(
            BuildUri("healthz"), cancellationToken).ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<HealthResponse>(response, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Lightweight unauthenticated RTT probe (<c>GET /healthz</c>) with <c>Cache-Control: no-cache, no-store</c>
    /// and <c>Accept: application/json</c>. Never sends <c>Authorization</c>, cookies, or user identity,
    /// and reuses the injected pooled <see cref="HttpClient"/>.
    /// </summary>
    public async Task<HealthResponse> ProbeHealthAsync(CancellationToken cancellationToken = default)
    {
        if (!ServerLatencyBoard.TryNormalizeProbeBaseUrl(_baseUri.AbsoluteUri, out string? canonicalBaseUrl))
        {
            throw new InvalidOperationException(
                "Health probe requires a valid http:// or https:// base URL without embedded credentials.");
        }

        using var request = new HttpRequestMessage(HttpMethod.Get, new Uri($"{canonicalBaseUrl}/healthz"));
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoCache = true, NoStore = true };

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.TooManyRequests)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken).ConfigureAwait(false);
        }

        return await ReadJsonOrThrowAsync<HealthResponse>(response, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Unauthenticated lightweight status probe (<c>GET /api/v1/status</c>) with <c>Cache-Control: no-cache, no-store</c>.
    /// Never sends <c>Authorization</c>, cookies, or user identity.
    /// Falls back to <c>GET /healthz</c> strictly on HTTP <c>404 Not Found</c>, preserving
    /// <see cref="PublicStatusResponse.ActiveUsers"/> and <see cref="PublicStatusResponse.MaxUsers"/> as <see langword="null"/>.
    /// </summary>
    public async Task<PublicStatusResponse> GetPublicStatusAsync(CancellationToken cancellationToken = default)
    {
        if (!ServerLatencyBoard.TryNormalizeProbeBaseUrl(_baseUri.AbsoluteUri, out string? canonicalBaseUrl))
        {
            throw new InvalidOperationException(
                "Status probe requires a valid http:// or https:// base URL without embedded credentials.");
        }

        Uri targetUri = new($"{canonicalBaseUrl}/api/v1/status");
        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoCache = true, NoStore = true };

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            using var healthRequest = new HttpRequestMessage(HttpMethod.Get, new Uri($"{canonicalBaseUrl}/healthz"));
            healthRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            healthRequest.Headers.CacheControl = new CacheControlHeaderValue { NoCache = true, NoStore = true };
            using HttpResponseMessage healthResponse = await _httpClient.SendAsync(healthRequest, cancellationToken)
                .ConfigureAwait(false);
            HealthResponse health = await ReadJsonOrThrowAsync<HealthResponse>(healthResponse, cancellationToken)
                .ConfigureAwait(false);
            return new PublicStatusResponse(
                Status: health.Status,
                Version: string.Empty,
                ChannelCount: 0,
                AllowAnonymous: false,
                ServerTime: string.Empty,
                ActiveUsers: null,
                MaxUsers: null,
                ServerLoopbackEnabled: null);
        }

        if (response.StatusCode == HttpStatusCode.TooManyRequests)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken).ConfigureAwait(false);
        }

        return await ReadJsonOrThrowAsync<PublicStatusResponse>(response, cancellationToken)
            .ConfigureAwait(false);
    }

    public async Task<ServerInfo> GetServerInfoAsync(CancellationToken cancellationToken = default)
    {
        using HttpResponseMessage response = await _httpClient.GetAsync(
            BuildUri("api/v1/server"), cancellationToken).ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<ServerInfo>(response, cancellationToken).ConfigureAwait(false);
    }

    public Task<IReadOnlyList<Channel>> ListChannelsAsync(CancellationToken cancellationToken = default) =>
        ListChannelsAsync(bearerToken: null, cancellationToken);

    /// <summary>
    /// Lists channels with an optional <c>Authorization: Bearer &lt;join JWT&gt;</c> header.
    /// Never sends <c>?identity=</c> or <c>X-Mumbo-Identity</c>.
    /// </summary>
    public async Task<IReadOnlyList<Channel>> ListChannelsAsync(
        string? bearerToken,
        CancellationToken cancellationToken = default)
    {
        Uri targetUri = BuildUri("api/v1/channels");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        string? rawToken = null;
        if (!string.IsNullOrWhiteSpace(bearerToken))
        {
            rawToken = ExtractBearerToken(bearerToken);
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        ChannelsResponse payload = await ReadJsonOrThrowAsync<ChannelsResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
        return payload.Channels;
    }

    public async Task<IReadOnlyList<PresenceParticipant>> GetPresenceAsync(
        CancellationToken cancellationToken = default)
    {
        using HttpResponseMessage response = await _httpClient.GetAsync(
            BuildUri("api/v1/presence"), cancellationToken).ConfigureAwait(false);
        PresenceResponse payload = await ReadJsonOrThrowAsync<PresenceResponse>(response, cancellationToken)
            .ConfigureAwait(false);
        return payload.Participants ?? [];
    }

    /// <summary>
    /// Subscribes to the real-time Server-Sent Events stream at <c>GET /api/v1/events</c>.
    /// Sends optional <c>Authorization: Bearer &lt;join JWT&gt;</c> via HTTP header ONLY (never query string).
    /// </summary>
    public IAsyncEnumerable<ServerEvent> StreamEventsAsync(
        string? lastEventId = null,
        CancellationToken cancellationToken = default) =>
        StreamEventsAsync(lastEventId, bearerToken: null, cancellationToken);

    /// <summary>
    /// Subscribes to the real-time Server-Sent Events stream at <c>GET /api/v1/events</c>.
    /// Sends optional <c>Authorization: Bearer &lt;join JWT&gt;</c> via HTTP header ONLY (never query string).
    /// </summary>
    public async IAsyncEnumerable<ServerEvent> StreamEventsAsync(
        string? lastEventId,
        string? bearerToken,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        Uri targetUri = BuildUri("api/v1/events");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("text/event-stream"));
        if (!string.IsNullOrWhiteSpace(lastEventId))
        {
            request.Headers.TryAddWithoutValidation("Last-Event-ID", lastEventId.Trim());
        }

        string? rawToken = null;
        if (!string.IsNullOrWhiteSpace(bearerToken))
        {
            rawToken = ExtractBearerToken(bearerToken);
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(
            request,
            HttpCompletionOption.ResponseHeadersRead,
            cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken, rawToken).ConfigureAwait(false);
        }

        await using Stream stream = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
        using var reader = new StreamReader(stream);

        string? currentEvent = null;
        string? currentId = null;
        var dataLines = new List<string>();

        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            string? line = await reader.ReadLineAsync(cancellationToken).ConfigureAwait(false);
            if (line is null)
            {
                if (TryBuildServerEvent(currentEvent, currentId, dataLines, out ServerEvent? trailing))
                {
                    yield return trailing;
                }

                yield break;
            }

            if (line.Length == 0)
            {
                if (TryBuildServerEvent(currentEvent, currentId, dataLines, out ServerEvent? ev))
                {
                    yield return ev;
                }

                currentEvent = null;
                currentId = null;
                dataLines.Clear();
                continue;
            }

            if (line.StartsWith(':'))
            {
                // Ignore SSE comment / keepalive lines.
                continue;
            }

            if (line.StartsWith("event:", StringComparison.Ordinal))
            {
                currentEvent = line["event:".Length..].Trim();
            }
            else if (line.StartsWith("id:", StringComparison.Ordinal))
            {
                currentId = line["id:".Length..].Trim();
            }
            else if (line.StartsWith("data:", StringComparison.Ordinal))
            {
                string value = line["data:".Length..];
                if (value.StartsWith(' '))
                {
                    value = value[1..];
                }

                dataLines.Add(value);
            }
        }
    }

    internal static bool TryBuildServerEvent(
        string? eventName,
        string? eventId,
        List<string> dataLines,
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out ServerEvent? result)
    {
        result = null;
        if (dataLines.Count == 0)
        {
            return false;
        }

        string rawJson = string.Join('\n', dataLines);
        ServerEvent? decoded;
        try
        {
            decoded = JsonSerializer.Deserialize<ServerEvent>(rawJson, JsonOptions);
        }
        catch (JsonException)
        {
            return false;
        }

        if (decoded is null)
        {
            return false;
        }

        string resolvedType = !string.IsNullOrWhiteSpace(decoded.Type)
            ? decoded.Type
            : (eventName ?? string.Empty);
        if (string.IsNullOrWhiteSpace(resolvedType))
        {
            return false;
        }

        bool hasWireEventId = !string.IsNullOrWhiteSpace(eventId)
            && !string.Equals(eventId.Trim(), "0", StringComparison.Ordinal);
        ulong? resolvedId = decoded.Id;
        if (hasWireEventId && resolvedId is null && ulong.TryParse(eventId, out ulong parsedId))
        {
            resolvedId = parsedId;
        }
        else if (!hasWireEventId && resolvedId == 0)
        {
            resolvedId = null;
        }

        result = decoded with { Id = resolvedId, Type = resolvedType, HasWireEventId = hasWireEventId };
        return true;
    }

    public async Task<Channel> CreateChannelAsync(
        CreateChannelRequest request,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        using HttpResponseMessage response = await _httpClient.PostAsJsonAsync(
            BuildUri("api/v1/channels"), request, JsonOptions, cancellationToken).ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<Channel>(response, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Atomically updates a channel via <c>PATCH /api/v1/channels/{id}</c> (session bearer auth).
    /// Empty string for <c>voice_node_id</c> or <c>stream_node_id</c> clears back to default routing.
    /// </summary>
    public async Task<Channel> UpdateChannelAsync(
        string channelId,
        UpdateChannelRequest request,
        string? bearerToken = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(request);
        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Patch, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        string? rawToken = null;
        if (!string.IsNullOrWhiteSpace(bearerToken))
        {
            rawToken = ExtractBearerToken(bearerToken);
            httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<Channel>(response, cancellationToken, rawToken, request.Password)
            .ConfigureAwait(false);
    }

    /// <summary>
    /// Requests a scoped LiveKit join token for a split Live-Stream room via
    /// <c>POST /api/v1/channels/{id}/live/token</c>. Authenticated with the active voice-room join JWT.
    /// Always sets <c>Cache-Control: no-store</c> and strictly redacts JWTs on error paths.
    /// </summary>
    public async Task<LiveTokenResponse> RequestLiveJoinTokenAsync(
        string channelId,
        string bearerToken,
        LiveStreamTokenRole role = LiveStreamTokenRole.Viewer,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/live/token");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(new LiveTokenRequest(role.ToWireName()), options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        try
        {
            return await ReadJsonOrThrowAsync<LiveTokenResponse>(response, cancellationToken, rawToken)
                .ConfigureAwait(false);
        }
        catch (MumboApiException ex)
        {
            throw RedactApiExceptionJwt(ex, rawToken);
        }
    }

    public async Task DeleteChannelAsync(string channelId, CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string encodedId = Uri.EscapeDataString(channelId);
        using HttpResponseMessage response = await _httpClient.DeleteAsync(
            BuildUri($"api/v1/channels/{encodedId}"), cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task<JoinTokenResponse> RequestJoinTokenAsync(
        string channelId,
        JoinTokenRequest request,
        CancellationToken cancellationToken = default,
        string? bearerToken = null)
    {
        (JoinTokenResponse token, _) = await RequestJoinTokenWithTimingAsync(
            channelId, request, cancellationToken, bearerToken).ConfigureAwait(false);
        return token;
    }

    /// <summary>
    /// Requests a channel join token and returns both the decoded payload and privacy-safe
    /// parsed <c>Server-Timing</c> durations (<c>acl</c>, <c>conflict</c>, <c>mint</c>).
    /// When <paramref name="bearerToken"/> is supplied, sends it strictly in the
    /// <c>Authorization: Bearer</c> header with <c>Cache-Control: no-store</c>.
    /// </summary>
    public async Task<(JoinTokenResponse Token, ServerTimingMetrics ServerTiming)> RequestJoinTokenWithTimingAsync(
        string channelId,
        JoinTokenRequest request,
        CancellationToken cancellationToken = default,
        string? bearerToken = null)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(request);
        string encodedId = Uri.EscapeDataString(channelId);
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/token");
        string? rawBearer = null;
        if (!string.IsNullOrWhiteSpace(bearerToken))
        {
            EnsureSameOrigin(targetUri);
            rawBearer = ExtractBearerToken(bearerToken);
        }

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        if (rawBearer is not null)
        {
            httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawBearer);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        ServerTimingMetrics timing = ParseServerTimingHeader(response);
        Volatile.Write(ref _lastJoinTokenServerTiming, timing);
        JoinTokenResponse token;
        try
        {
            token = await ReadJsonOrThrowAsync<JoinTokenResponse>(
                response,
                cancellationToken,
                redactedToken: rawBearer,
                extraSecret: request.Password)
                .ConfigureAwait(false);
        }
        catch (MumboApiException ex)
        {
            MumboApiException scrubbed = RedactApiExceptionJwt(ex, secretToken: rawBearer);
            if (!string.IsNullOrEmpty(request.Password))
            {
                scrubbed = RedactApiExceptionJwt(scrubbed, secretToken: request.Password);
            }

            throw scrubbed;
        }
        return (token, timing);
    }

    /// <summary>
    /// Refreshes a channel join token via <c>POST /api/v1/channels/{id}/token/refresh</c>.
    /// Modern clients always send an explicit <see cref="RefreshJoinTokenRequest.PreferredAudioMixMode"/>
    /// (<c>"mixed"</c> or <c>"direct"</c>). Never logs bearer tokens, previous tokens, or passwords.
    /// </summary>
    public async Task<JoinTokenResponse> RefreshJoinTokenAsync(
        string channelId,
        RefreshJoinTokenRequest request,
        CancellationToken cancellationToken = default,
        string? bearerToken = null)
    {
        (JoinTokenResponse token, _) = await RefreshJoinTokenWithTimingAsync(
            channelId, request, cancellationToken, bearerToken).ConfigureAwait(false);
        return token;
    }

    /// <summary>
    /// Refreshes a channel join token via <c>POST /api/v1/channels/{id}/token/refresh</c> and returns
    /// both the refreshed token payload and parsed <c>Server-Timing</c> durations.
    /// </summary>
    public async Task<(JoinTokenResponse Token, ServerTimingMetrics ServerTiming)> RefreshJoinTokenWithTimingAsync(
        string channelId,
        RefreshJoinTokenRequest request,
        CancellationToken cancellationToken = default,
        string? bearerToken = null)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(request);
        string encodedId = Uri.EscapeDataString(channelId);
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/token/refresh");
        string? rawBearer = null;
        if (!string.IsNullOrWhiteSpace(bearerToken))
        {
            EnsureSameOrigin(targetUri);
            rawBearer = ExtractBearerToken(bearerToken);
        }

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        if (rawBearer is not null)
        {
            httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawBearer);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        ServerTimingMetrics timing = ParseServerTimingHeader(response);
        Volatile.Write(ref _lastJoinTokenServerTiming, timing);
        try
        {
            JoinTokenResponse token = await ReadJsonOrThrowAsync<JoinTokenResponse>(
                response,
                cancellationToken,
                redactedToken: rawBearer ?? request.PreviousToken,
                extraSecret: request.Password).ConfigureAwait(false);
            return (token, timing);
        }
        catch (MumboApiException ex)
        {
            MumboApiException scrubbed = RedactApiExceptionJwt(ex, secretToken: rawBearer);
            if (!string.IsNullOrEmpty(request.PreviousToken))
            {
                scrubbed = RedactApiExceptionJwt(scrubbed, secretToken: request.PreviousToken);
            }

            if (!string.IsNullOrEmpty(request.Password))
            {
                scrubbed = RedactApiExceptionJwt(scrubbed, secretToken: request.Password);
            }

            throw scrubbed;
        }
    }

    #region Audio Mix Preferences API (ADR-0009)

    /// <summary>
    /// Fetches the caller's effective downlink audio-mix preferences and revision/ACK state via
    /// <c>GET /api/v1/channels/{id}/audio-mix/preferences</c>, authenticated strictly by the
    /// active voice-room join JWT.
    /// </summary>
    public async Task<AudioMixPreferences> GetAudioMixPreferencesAsync(
        string channelId,
        string joinBearerToken,
        string? expectedIdentity = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string encodedId = Uri.EscapeDataString(channelId);
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/audio-mix/preferences");
        EnsureSameOrigin(targetUri);
        string rawToken = ExtractBearerToken(joinBearerToken);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Get, targetUri);
        AttachAudioMixAuthHeaders(httpRequest, rawToken, expectedIdentity);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        try
        {
            return await ReadJsonOrThrowAsync<AudioMixPreferences>(
                response, cancellationToken, redactedToken: rawToken).ConfigureAwait(false);
        }
        catch (MumboApiException ex)
        {
            throw RedactApiExceptionJwt(ex, secretToken: rawToken);
        }
    }

    /// <summary>
    /// Updates the caller's downlink audio-mix mode and/or per-speaker preferences via
    /// <c>PUT /api/v1/channels/{id}/audio-mix/preferences</c>, authenticated strictly by the
    /// active voice-room join JWT.
    /// </summary>
    public async Task<AudioMixPreferences> PutAudioMixPreferencesAsync(
        string channelId,
        AudioMixPreferencesUpdate update,
        string joinBearerToken,
        string? expectedIdentity = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(update);
        if (!string.IsNullOrWhiteSpace(update.Identity)
            && AudioMixConstants.IsMixerIdentity(update.Identity))
        {
            throw new ArgumentException("Reserved mixer identity cannot be used.", nameof(update));
        }

        if (update.Speakers is not null
            && !AudioMixConstants.TryValidateSpeakerPreferences(update.Speakers, out string? validationError))
        {
            throw new ArgumentException(validationError ?? "Invalid speaker preferences.", nameof(update));
        }

        string encodedId = Uri.EscapeDataString(channelId);
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/audio-mix/preferences");
        EnsureSameOrigin(targetUri);
        string rawToken = ExtractBearerToken(joinBearerToken);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Put, targetUri)
        {
            Content = JsonContent.Create(update, options: JsonOptions),
        };
        AttachAudioMixAuthHeaders(httpRequest, rawToken, expectedIdentity);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        try
        {
            return await ReadJsonOrThrowAsync<AudioMixPreferences>(
                response, cancellationToken, redactedToken: rawToken).ConfigureAwait(false);
        }
        catch (MumboApiException ex)
        {
            throw RedactApiExceptionJwt(ex, secretToken: rawToken);
        }
    }

    /// <summary>
    /// Resets the caller's downlink audio-mix preferences to defaults via
    /// <c>DELETE /api/v1/channels/{id}/audio-mix/preferences</c>, authenticated strictly by the
    /// active voice-room join JWT.
    /// </summary>
    public async Task<AudioMixPreferences> DeleteAudioMixPreferencesAsync(
        string channelId,
        string joinBearerToken,
        string? expectedIdentity = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string encodedId = Uri.EscapeDataString(channelId);
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/audio-mix/preferences");
        EnsureSameOrigin(targetUri);
        string rawToken = ExtractBearerToken(joinBearerToken);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Delete, targetUri);
        AttachAudioMixAuthHeaders(httpRequest, rawToken, expectedIdentity);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        try
        {
            return await ReadJsonOrThrowAsync<AudioMixPreferences>(
                response, cancellationToken, redactedToken: rawToken).ConfigureAwait(false);
        }
        catch (MumboApiException ex)
        {
            throw RedactApiExceptionJwt(ex, secretToken: rawToken);
        }
    }

    private static void AttachAudioMixAuthHeaders(
        HttpRequestMessage request,
        string rawJoinToken,
        string? expectedIdentity)
    {
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawJoinToken);
        if (!string.IsNullOrWhiteSpace(expectedIdentity))
        {
            if (AudioMixConstants.IsMixerIdentity(expectedIdentity))
            {
                throw new ArgumentException("Reserved mixer identity cannot be asserted.", nameof(expectedIdentity));
            }

            string sanitizedIdentity = SanitizeHeaderValue(expectedIdentity);
            if (sanitizedIdentity.Length > 0)
            {
                request.Headers.TryAddWithoutValidation("X-Mumbo-Identity", sanitizedIdentity);
            }
        }
    }

    #endregion

    #region User Account Auth API

    /// <summary>Creates a hybrid user session via <c>POST /api/v1/auth/session</c> with <c>Cache-Control: no-store</c>.</summary>
    public async Task<AuthSessionResponse> CreateAuthSessionAsync(
        AuthSessionRequest request,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        Uri targetUri = BuildUri("api/v1/auth/session");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            MumboApiException raw = await BuildApiExceptionAsync(
                response,
                cancellationToken,
                redactedToken: request.Password,
                extraSecret: request.Passphrase).ConfigureAwait(false);
            string safeMessage = ModerationErrorFormatter.RedactTokens(
                raw.Message,
                request.Password,
                request.Passphrase,
                request.InviteCode);
            string prefix = $"Mumbo API error ({(int)raw.StatusCode} {raw.ErrorCode}): ";
            string detail = safeMessage.StartsWith(prefix, StringComparison.Ordinal)
                ? safeMessage[prefix.Length..]
                : safeMessage;
            throw new MumboApiException(raw.StatusCode, raw.ErrorCode, detail, raw.RetryAfter);
        }

        AuthSessionResponse? session = await response.Content
            .ReadFromJsonAsync<AuthSessionResponse>(JsonOptions, cancellationToken)
            .ConfigureAwait(false);
        return session ?? throw new InvalidOperationException(
            $"Server returned empty JSON body for {nameof(AuthSessionResponse)}.");
    }

    /// <summary>Rotates a single-use refresh token via <c>POST /api/v1/auth/refresh</c> with <c>Cache-Control: no-store</c>.</summary>
    public async Task<AuthSessionResponse> RefreshAuthSessionAsync(
        AuthRefreshRequest request,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        Uri targetUri = BuildUri("api/v1/auth/refresh");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<AuthSessionResponse>(
            response,
            cancellationToken,
            redactedToken: request.RefreshToken).ConfigureAwait(false);
    }

    /// <summary>Revokes the current session token family via <c>POST /api/v1/auth/logout</c>.</summary>
    public async Task LogoutAuthSessionAsync(
        string? accessToken,
        AuthLogoutRequest? request = null,
        CancellationToken cancellationToken = default)
    {
        Uri targetUri = BuildUri("api/v1/auth/logout");
        EnsureSameOrigin(targetUri);

        string? rawAccess = null;
        if (!string.IsNullOrWhiteSpace(accessToken))
        {
            rawAccess = ExtractBearerToken(accessToken);
        }

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = request is null ? null : JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        if (rawAccess is not null)
        {
            httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawAccess);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(
                response,
                cancellationToken,
                redactedToken: rawAccess,
                extraSecret: request?.RefreshToken).ConfigureAwait(false);
        }
    }

    /// <summary>Returns the authenticated account identity via <c>GET /api/v1/auth/me</c>.</summary>
    public async Task<AuthMeResponse> GetAuthMeAsync(
        string accessToken,
        CancellationToken cancellationToken = default)
    {
        string rawAccess = ExtractBearerToken(accessToken);
        Uri targetUri = BuildUri("api/v1/auth/me");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Get, targetUri);
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawAccess);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<AuthMeResponse>(
            response,
            cancellationToken,
            redactedToken: rawAccess).ConfigureAwait(false);
    }

    #endregion

    /// <summary>
    /// Performs a best-effort, bounded-timeout DNS resolve and optional TCP/TLS pre-connect
    /// against the SFU endpoint announced by <c>GET /api/v1/server</c>.
    /// Fails closed on embedded userinfo, backslashes, port 0, or non-ws(s)/non-http(s) schemes.
    /// Never sends authentication tokens or HTTP/WebSocket application bytes, and never throws.
    /// </summary>
    public Task<bool> PrewarmLiveKitEndpointAsync(
        string? liveKitUrl,
        CancellationToken cancellationToken = default) =>
        PrewarmLiveKitEndpointCoreAsync(
            liveKitUrl,
            DefaultPrewarmTimeout,
            dnsResolver: null,
            tcpTlsConnector: null,
            cancellationToken);

    /// <summary>
    /// Validates a LiveKit endpoint URL for pre-warming without retaining query strings,
    /// fragments, or credentials. Rejects non-ws(s)/non-http(s) schemes, backslashes,
    /// control characters, embedded userinfo (<c>@</c>), missing host, or port 0.
    /// </summary>
    public static bool TryValidatePrewarmEndpoint(
        string? liveKitUrl,
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out Uri? endpoint,
        out bool useTls)
    {
        endpoint = null;
        useTls = false;
        if (string.IsNullOrWhiteSpace(liveKitUrl))
        {
            return false;
        }

        string trimmed = liveKitUrl.Trim();
        if (trimmed.Contains('\\', StringComparison.Ordinal) || trimmed.Any(char.IsControl))
        {
            return false;
        }

        int schemeSep = trimmed.IndexOf("://", StringComparison.Ordinal);
        if (schemeSep <= 0)
        {
            return false;
        }

        string rawScheme = trimmed[..schemeSep].ToLowerInvariant();
        if (rawScheme is not ("ws" or "wss" or "http" or "https"))
        {
            return false;
        }

        // Fail closed if authority contains userinfo ('@') before the first path/query/fragment delimiter.
        string afterScheme = trimmed[(schemeSep + 3)..];
        int authorityEnd = afterScheme.IndexOfAny(['/', '?', '#']);
        string authority = authorityEnd >= 0 ? afterScheme[..authorityEnd] : afterScheme;
        if (string.IsNullOrWhiteSpace(authority) || authority.Contains('@', StringComparison.Ordinal))
        {
            return false;
        }

        // Explicitly reject port 0 before Uri normalization can mask it.
        int colonIdx = authority.LastIndexOf(':');
        if (colonIdx >= 0 && !authority.EndsWith(']'))
        {
            string portText = authority[(colonIdx + 1)..];
            if (portText.Length == 0
                || !int.TryParse(portText, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int explicitPort)
                || explicitPort is <= 0 or > 65535)
            {
                return false;
            }
        }

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? parsed))
        {
            return false;
        }

        if (!string.IsNullOrEmpty(parsed.UserInfo) || string.IsNullOrWhiteSpace(parsed.Host))
        {
            return false;
        }

        bool tls = rawScheme is "wss" or "https";
        int port = parsed.IsDefaultPort ? (tls ? 443 : 80) : parsed.Port;
        if (port is <= 0 or > 65535)
        {
            return false;
        }

        var builder = new UriBuilder(rawScheme, parsed.Host, port);
        endpoint = builder.Uri;
        useTls = tls;
        return true;
    }

    internal static async Task<bool> PrewarmLiveKitEndpointCoreAsync(
        string? liveKitUrl,
        TimeSpan timeout,
        Func<string, CancellationToken, Task<IPAddress[]>>? dnsResolver,
        Func<string, int, bool, IPAddress[], CancellationToken, Task>? tcpTlsConnector,
        CancellationToken cancellationToken)
    {
        if (!TryValidatePrewarmEndpoint(liveKitUrl, out Uri? endpoint, out bool useTls))
        {
            return false;
        }

        if (timeout <= TimeSpan.Zero)
        {
            return false;
        }

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutCts.CancelAfter(timeout);
        CancellationToken ct = timeoutCts.Token;

        try
        {
            IPAddress[] addresses = dnsResolver is not null
                ? await dnsResolver(endpoint.DnsSafeHost, ct).ConfigureAwait(false)
                : await Dns.GetHostAddressesAsync(endpoint.DnsSafeHost, ct).ConfigureAwait(false);
            if (addresses.Length == 0)
            {
                return false;
            }

            if (tcpTlsConnector is not null)
            {
                await tcpTlsConnector(endpoint.DnsSafeHost, endpoint.Port, useTls, addresses, ct)
                    .ConfigureAwait(false);
                return true;
            }

            if (useTls)
            {
                using var tcp = new TcpClient();
                await tcp.ConnectAsync(addresses[0], endpoint.Port, ct).ConfigureAwait(false);
                await using var ssl = new SslStream(tcp.GetStream(), leaveInnerStreamOpen: false);
                await ssl.AuthenticateAsClientAsync(
                    new SslClientAuthenticationOptions
                    {
                        TargetHost = endpoint.DnsSafeHost,
                    },
                    ct).ConfigureAwait(false);
            }

            return true;
        }
        catch
        {
            // Pre-warm is strictly best-effort and must never throw or leak endpoints/credentials.
            return false;
        }
    }

    private static ServerTimingMetrics ParseServerTimingHeader(HttpResponseMessage response) =>
        response.Headers.TryGetValues("Server-Timing", out IEnumerable<string>? values)
            ? ServerTimingMetrics.Parse(values)
            : ServerTimingMetrics.Empty;

    /// <summary>Creates an ephemeral private server audio loopback session.</summary>
    public async Task<LoopbackSessionResponse> CreateLoopbackSessionAsync(
        CreateLoopbackSessionRequest request,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        using HttpResponseMessage response = await _httpClient.PostAsJsonAsync(
            BuildUri("api/v1/loopback/session"), request, JsonOptions, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<LoopbackSessionResponse>(response, cancellationToken)
            .ConfigureAwait(false);
    }

    /// <summary>Idempotently deletes an ephemeral private server audio loopback session.</summary>
    public async Task DeleteLoopbackSessionAsync(
        string sessionId,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(sessionId))
        {
            throw new ArgumentException("Loopback session ID must not be empty.", nameof(sessionId));
        }

        string encodedId = Uri.EscapeDataString(sessionId.Trim());
        using HttpResponseMessage response = await _httpClient.DeleteAsync(
            BuildUri($"api/v1/loopback/session/{encodedId}"), cancellationToken)
            .ConfigureAwait(false);
        if (!response.IsSuccessStatusCode && response.StatusCode != HttpStatusCode.NotFound)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Uploads an image attachment via <c>POST /api/v1/attachments</c> using <c>multipart/form-data</c>.
    /// Sends the bearer join token strictly to the configured server origin and never leaks it in errors.
    /// </summary>
    public async Task<AttachmentResponse> UploadAttachmentAsync(
        byte[] data,
        string mimeType,
        string fileName,
        string bearerToken,
        string? channelId = null,
        string? recipientIdentity = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(data);
        if (data.Length == 0)
        {
            throw new ArgumentException("Attachment payload must not be empty.", nameof(data));
        }

        if (data.Length > AttachmentUploadLimits.MaxUploadBytes)
        {
            throw new MumboApiException(
                HttpStatusCode.RequestEntityTooLarge,
                "payload_too_large",
                $"Attachment exceeds maximum allowed size of {AttachmentUploadLimits.FormatFileSize(AttachmentUploadLimits.MaxUploadBytes)}.");
        }

        string normalizedMime = AttachmentUploadLimits.NormalizeMimeType(mimeType);
        if (!AttachmentUploadLimits.IsAllowedMimeType(normalizedMime))
        {
            throw new MumboApiException(
                HttpStatusCode.UnsupportedMediaType,
                "unsupported_media_type",
                "Only PNG, JPEG, WebP, and GIF image attachments are supported.");
        }

        string rawToken = ExtractBearerToken(bearerToken);
        Uri targetUri = BuildUri("api/v1/attachments");
        EnsureSameOrigin(targetUri);

        using var form = new MultipartFormDataContent();
        if (!string.IsNullOrWhiteSpace(channelId))
        {
            form.Add(new StringContent(channelId.Trim()), "channel_id");
        }

        if (!string.IsNullOrWhiteSpace(recipientIdentity))
        {
            form.Add(new StringContent(recipientIdentity.Trim()), "recipient_identity");
        }

        var fileContent = new ByteArrayContent(data);
        fileContent.Headers.ContentType = new MediaTypeHeaderValue(normalizedMime);
        form.Add(fileContent, "file", SanitizeUploadFileName(fileName));

        using var request = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = form,
        };
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        AttachmentResponse attachment = await ReadJsonOrThrowAsync<AttachmentResponse>(
            response, cancellationToken, rawToken).ConfigureAwait(false);
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachment.Id))
        {
            throw new InvalidDataException("Server returned an invalid attachment ID.");
        }

        return attachment;
    }

    /// <summary>
    /// Attaches a Live Photo companion video (<c>video/mp4</c> or <c>video/quicktime</c>) to an existing
    /// attachment via <c>PUT /api/v1/attachments/{id}/live-video</c>.
    /// Sends the bearer join token strictly to the configured server origin and never leaks it in errors.
    /// </summary>
    public async Task<AttachmentResponse> UploadAttachmentLiveVideoAsync(
        string attachmentId,
        byte[] data,
        string mimeType,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            throw new ArgumentException("Attachment ID must match ^att_[0-9a-f]{32}$.", nameof(attachmentId));
        }

        ArgumentNullException.ThrowIfNull(data);
        if (data.Length == 0)
        {
            throw new ArgumentException("Live Photo companion video payload must not be empty.", nameof(data));
        }

        if (data.Length > AttachmentUploadLimits.MaxLiveVideoBytes)
        {
            throw new MumboApiException(
                HttpStatusCode.RequestEntityTooLarge,
                "payload_too_large",
                $"Live Photo video exceeds maximum allowed size of {AttachmentUploadLimits.FormatFileSize(AttachmentUploadLimits.MaxLiveVideoBytes)}.");
        }

        string normalizedMime = AttachmentUploadLimits.NormalizeMimeType(mimeType);
        if (!AttachmentUploadLimits.IsAllowedLiveVideoMimeType(normalizedMime))
        {
            throw new MumboApiException(
                HttpStatusCode.UnsupportedMediaType,
                "unsupported_media_type",
                "Only MP4 and QuickTime (MOV) Live Photo companion videos are supported.");
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(attachmentId);
        Uri targetUri = BuildUri($"api/v1/attachments/{encodedId}/live-video");
        EnsureSameOrigin(targetUri);

        using var content = new ByteArrayContent(data);
        content.Headers.ContentType = new MediaTypeHeaderValue(normalizedMime);

        using var request = new HttpRequestMessage(HttpMethod.Put, targetUri)
        {
            Content = content,
        };
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        AttachmentResponse attachment = await ReadJsonOrThrowAsync<AttachmentResponse>(
            response, cancellationToken, rawToken).ConfigureAwait(false);
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachment.Id))
        {
            throw new InvalidDataException("Server returned an invalid attachment ID.");
        }

        return attachment;
    }

    /// <summary>
    /// Downloads an authenticated attachment (<c>original</c>, <c>thumb</c>, or <c>live_video</c>) via
    /// <c>GET /api/v1/attachments/{id}?variant=...</c>, supporting <c>If-None-Match</c> ETag revalidation,
    /// optional HTTP <c>Range</c> / <c>206 Partial Content</c> for <c>live_video</c>,
    /// <c>X-Content-Type-Options: nosniff</c>, variant-scoped MIME allowlist validation, and bounded byte streaming.
    /// </summary>
    public async Task<AttachmentDownloadResult> DownloadAttachmentAsync(
        string attachmentId,
        string bearerToken,
        AttachmentVariant variant = AttachmentVariant.Original,
        string? ifNoneMatch = null,
        int? maxResponseBytes = null,
        CancellationToken cancellationToken = default,
        string? rangeHeader = null)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            throw new ArgumentException("Attachment ID must match ^att_[0-9a-f]{32}$.", nameof(attachmentId));
        }

        int effectiveMaxBytes = maxResponseBytes ?? (variant == AttachmentVariant.LiveVideo
            ? AttachmentUploadLimits.MaxLiveVideoBytes
            : AttachmentUploadLimits.MaxUploadBytes);
        if (effectiveMaxBytes <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxResponseBytes), "Maximum response bytes must be positive.");
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(attachmentId);
        Uri targetUri = BuildUri($"api/v1/attachments/{encodedId}?variant={variant.ToWireName()}");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);
        if (!string.IsNullOrWhiteSpace(ifNoneMatch))
        {
            string sanitizedEtag = SanitizeHeaderValue(ifNoneMatch);
            if (sanitizedEtag.Length > 0)
            {
                request.Headers.TryAddWithoutValidation("If-None-Match", sanitizedEtag);
            }
        }

        if (variant == AttachmentVariant.LiveVideo && !string.IsNullOrWhiteSpace(rangeHeader))
        {
            string sanitizedRange = SanitizeHeaderValue(rangeHeader);
            if (sanitizedRange.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase))
            {
                request.Headers.TryAddWithoutValidation("Range", sanitizedRange);
            }
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(
            request,
            HttpCompletionOption.ResponseHeadersRead,
            cancellationToken).ConfigureAwait(false);

        string? eTag = ReadETag(response);
        if (response.StatusCode == HttpStatusCode.NotModified)
        {
            return AttachmentDownloadResult.NotModified(eTag);
        }

        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken, rawToken).ConfigureAwait(false);
        }

        if (response.Headers.TryGetValues("X-Content-Type-Options", out IEnumerable<string>? nosniffValues)
            && !nosniffValues.Any(v => string.Equals(v.Trim(), "nosniff", StringComparison.OrdinalIgnoreCase)))
        {
            throw new InvalidDataException("Attachment response violated X-Content-Type-Options: nosniff policy.");
        }

        string normalizedMime = AttachmentUploadLimits.NormalizeMimeType(
            response.Content.Headers.ContentType?.MediaType);
        if (!AttachmentUploadLimits.IsAllowedMimeType(normalizedMime, variant))
        {
            throw new MumboApiException(
                HttpStatusCode.UnsupportedMediaType,
                "unsupported_media_type",
                "Server returned a disallowed attachment content type.");
        }

        if (response.Content.Headers.ContentLength is long contentLength && contentLength > effectiveMaxBytes)
        {
            throw new MumboApiException(
                HttpStatusCode.RequestEntityTooLarge,
                "payload_too_large",
                $"Attachment download exceeds maximum allowed size of {AttachmentUploadLimits.FormatFileSize(effectiveMaxBytes)}.");
        }

        byte[] bytes = await ReadBoundedBytesAsync(response.Content, effectiveMaxBytes, cancellationToken)
            .ConfigureAwait(false);

        string? acceptRanges = response.Headers.TryGetValues("Accept-Ranges", out IEnumerable<string>? arValues)
            ? arValues.FirstOrDefault()?.Trim()
            : null;

        if (response.StatusCode == HttpStatusCode.PartialContent)
        {
            string? contentRange = response.Content.Headers.TryGetValues("Content-Range", out IEnumerable<string>? crValues)
                ? crValues.FirstOrDefault()?.Trim()
                : null;
            if (string.IsNullOrEmpty(contentRange) && response.Content.Headers.ContentRange is { } parsedRange)
            {
                contentRange = parsedRange.ToString();
            }

            long? totalLength = response.Content.Headers.ContentRange?.Length ?? ParseContentRangeTotalLength(contentRange);
            return AttachmentDownloadResult.Partial(
                bytes,
                normalizedMime,
                eTag,
                contentRange,
                acceptRanges,
                totalLength);
        }

        return AttachmentDownloadResult.FromData(bytes, normalizedMime, eTag, acceptRanges);
    }

    private static long? ParseContentRangeTotalLength(string? contentRange)
    {
        if (string.IsNullOrWhiteSpace(contentRange))
        {
            return null;
        }

        int slash = contentRange.LastIndexOf('/');
        if (slash < 0 || slash + 1 >= contentRange.Length)
        {
            return null;
        }

        string totalText = contentRange[(slash + 1)..].Trim();
        if (totalText == "*")
        {
            return null;
        }

        return long.TryParse(
            totalText,
            System.Globalization.NumberStyles.None,
            System.Globalization.CultureInfo.InvariantCulture,
            out long total) && total >= 0
            ? total
            : null;
    }

    /// <summary>Posts a persistent channel message with optional validated image attachment IDs.</summary>
    public async Task<MessageMutationResponse> SendChannelMessageAsync(
        string channelId,
        CreateMessageRequest request,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (string.IsNullOrWhiteSpace(request.ClientMsgId))
        {
            throw new ArgumentException("client_msg_id must not be empty.", nameof(request));
        }

        int attachmentCount = request.AttachmentIds?.Count ?? 0;
        if (attachmentCount > AttachmentUploadLimits.MaxAttachmentsPerMessage)
        {
            throw new ArgumentException(
                $"A message may include at most {AttachmentUploadLimits.MaxAttachmentsPerMessage} attachments.",
                nameof(request));
        }

        if (request.AttachmentIds is not null)
        {
            foreach (string id in request.AttachmentIds)
            {
                if (!AttachmentUploadLimits.IsValidAttachmentId(id))
                {
                    throw new ArgumentException($"Invalid attachment ID '{id}'.", nameof(request));
                }
            }
        }

        if (string.IsNullOrWhiteSpace(request.Body) && attachmentCount == 0)
        {
            throw new ArgumentException("Message body or at least one attachment is required.", nameof(request));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/messages");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageMutationResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>
    /// Edits an existing channel message authored by the caller
    /// (<c>PATCH /api/v1/channels/{id}/messages/{messageId}</c>).
    /// </summary>
    public async Task<MessageMutationResponse> UpdateChannelMessageAsync(
        string channelId,
        string messageId,
        UpdateMessageRequest request,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        if (string.IsNullOrWhiteSpace(messageId))
        {
            throw new ArgumentException("Message ID must not be empty.", nameof(messageId));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (request.Body is null)
        {
            throw new ArgumentException("Message body must not be null.", nameof(request));
        }

        if (Encoding.UTF8.GetByteCount(request.Body) > AttachmentUploadLimits.MaxMessageBodyBytes)
        {
            throw new ArgumentException(
                $"Message body exceeds {AttachmentUploadLimits.MaxMessageBodyBytes} UTF-8 bytes.",
                nameof(request));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedChannelId = Uri.EscapeDataString(channelId.Trim());
        string encodedMessageId = Uri.EscapeDataString(messageId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedChannelId}/messages/{encodedMessageId}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Patch, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageMutationResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Deletes a channel message as a tombstone (<c>DELETE /api/v1/channels/{id}/messages/{messageId}</c>).</summary>
    public async Task<MessageDeleteResponse> DeleteChannelMessageAsync(
        string channelId,
        string messageId,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        if (string.IsNullOrWhiteSpace(messageId))
        {
            throw new ArgumentException("Message ID must not be empty.", nameof(messageId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedChannelId = Uri.EscapeDataString(channelId.Trim());
        string encodedMessageId = Uri.EscapeDataString(messageId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedChannelId}/messages/{encodedMessageId}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Delete, targetUri);
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageDeleteResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Adds an emoji reaction to a channel message (<c>PUT /api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}</c>).</summary>
    public Task<MessageReactionResponse> AddChannelMessageReactionAsync(
        string channelId,
        string messageId,
        string emoji,
        string bearerToken,
        CancellationToken cancellationToken = default) =>
        SendChannelMessageReactionAsync(HttpMethod.Put, channelId, messageId, emoji, bearerToken, cancellationToken);

    /// <summary>Removes caller's emoji reaction from a channel message (<c>DELETE /api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}</c>).</summary>
    public Task<MessageReactionResponse> RemoveChannelMessageReactionAsync(
        string channelId,
        string messageId,
        string emoji,
        string bearerToken,
        CancellationToken cancellationToken = default) =>
        SendChannelMessageReactionAsync(HttpMethod.Delete, channelId, messageId, emoji, bearerToken, cancellationToken);

    private async Task<MessageReactionResponse> SendChannelMessageReactionAsync(
        HttpMethod method,
        string channelId,
        string messageId,
        string emoji,
        string bearerToken,
        CancellationToken cancellationToken)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        if (string.IsNullOrWhiteSpace(messageId))
        {
            throw new ArgumentException("Message ID must not be empty.", nameof(messageId));
        }

        if (!MessageReactionPolicy.IsValidEmojiInput(emoji, out string normalizedEmoji))
        {
            throw new ArgumentException("Emoji reaction is invalid.", nameof(emoji));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedChannelId = Uri.EscapeDataString(channelId.Trim());
        string encodedMessageId = Uri.EscapeDataString(messageId.Trim());
        string encodedEmoji = Uri.EscapeDataString(normalizedEmoji);
        Uri targetUri = BuildUri($"api/v1/channels/{encodedChannelId}/messages/{encodedMessageId}/reactions/{encodedEmoji}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(method, targetUri);
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageReactionResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Lists paginated channel message history (newest-first).</summary>
    public async Task<MessageListResponse> ListChannelMessagesAsync(
        string channelId,
        string? before = null,
        int limit = 50,
        string? bearerToken = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        int boundedLimit = Math.Clamp(limit, 1, 100);
        string encodedId = Uri.EscapeDataString(channelId.Trim());
        string query = string.IsNullOrWhiteSpace(before)
            ? $"limit={boundedLimit}"
            : $"before={Uri.EscapeDataString(before.Trim())}&limit={boundedLimit}";
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/messages?{query}");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        string? rawToken = null;
        if (!string.IsNullOrWhiteSpace(bearerToken))
        {
            rawToken = ExtractBearerToken(bearerToken);
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        MessageListResponse payload = await ReadJsonOrThrowAsync<MessageListResponse>(
            response, cancellationToken, rawToken).ConfigureAwait(false);
        return payload.Messages is null ? payload with { Messages = [] } : payload;
    }

    /// <summary>
    /// Downloads a user's avatar via <c>GET /api/v1/users/{id}/avatar</c> using header-only bearer auth
    /// and optional <c>If-None-Match</c> ETag revalidation.
    /// Returns <see langword="null"/> when the user has no uploaded avatar (<c>404 Not Found</c>).
    /// </summary>
    public async Task<AttachmentDownloadResult?> DownloadUserAvatarAsync(
        string userId,
        string bearerToken,
        string? ifNoneMatch = null,
        int maxResponseBytes = 2 * 1024 * 1024,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(userId))
        {
            throw new ArgumentException("User ID must not be empty.", nameof(userId));
        }

        if (maxResponseBytes <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxResponseBytes), "Maximum response bytes must be positive.");
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(userId.Trim());
        Uri targetUri = BuildUri($"api/v1/users/{encodedId}/avatar");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);
        if (!string.IsNullOrWhiteSpace(ifNoneMatch))
        {
            string sanitizedEtag = SanitizeHeaderValue(ifNoneMatch);
            if (sanitizedEtag.Length > 0)
            {
                if (!sanitizedEtag.StartsWith('"') && !sanitizedEtag.StartsWith("W/\"", StringComparison.Ordinal))
                {
                    sanitizedEtag = $"\"{sanitizedEtag}\"";
                }

                request.Headers.TryAddWithoutValidation("If-None-Match", sanitizedEtag);
            }
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(
            request,
            HttpCompletionOption.ResponseHeadersRead,
            cancellationToken).ConfigureAwait(false);

        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return null;
        }

        string? eTag = ReadETag(response);
        if (response.StatusCode == HttpStatusCode.NotModified)
        {
            return AttachmentDownloadResult.NotModified(eTag);
        }

        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken, rawToken).ConfigureAwait(false);
        }

        string normalizedMime = AttachmentUploadLimits.NormalizeMimeType(
            response.Content.Headers.ContentType?.MediaType);
        if (!AttachmentUploadLimits.IsAllowedMimeType(normalizedMime))
        {
            throw new MumboApiException(
                HttpStatusCode.UnsupportedMediaType,
                "unsupported_media_type",
                "Server returned a disallowed avatar content type.");
        }

        if (response.Content.Headers.ContentLength is long contentLength && contentLength > maxResponseBytes)
        {
            throw new MumboApiException(
                HttpStatusCode.RequestEntityTooLarge,
                "payload_too_large",
                "Avatar response exceeds maximum allowed size.");
        }

        byte[] bytes = await ReadBoundedBytesAsync(response.Content, maxResponseBytes, cancellationToken)
            .ConfigureAwait(false);
        return AttachmentDownloadResult.FromData(bytes, normalizedMime, eTag);
    }

    /// <summary>Fetches a user's profile via <c>GET /api/v1/users/{id}/profile</c>.</summary>
    public async Task<UserProfile> GetUserProfileAsync(
        string userId,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeValidatedUserId(userId);
        string rawToken = ExtractBearerToken(bearerToken);
        Uri targetUri = BuildUri($"api/v1/users/{encodedId}/profile");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<UserProfile>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Updates the authenticated user's own profile via <c>PATCH /api/v1/users/{id}/profile</c>.</summary>
    public async Task<UserProfile> UpdateUserProfileAsync(
        string userId,
        UpdateUserProfileRequest request,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (request.DisplayName is null && request.Bio is null)
        {
            throw new UserProfileValidationException(
                UserProfileValidationError.EmptyUpdate,
                "No profile changes to save.");
        }

        string encodedId = EncodeValidatedUserId(userId);
        string rawToken = ExtractBearerToken(bearerToken);
        Uri targetUri = BuildUri($"api/v1/users/{encodedId}/profile");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Patch, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<UserProfile>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Uploads raw validated avatar bytes via <c>PUT /api/v1/users/{id}/avatar</c>.</summary>
    public async Task<AvatarUploadResponse> UploadUserAvatarAsync(
        string userId,
        byte[] data,
        string contentType,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeValidatedUserId(userId);
        string rawToken = ExtractBearerToken(bearerToken);
        UserProfileValidationResult validation = UserProfileValidation.ValidateAvatarUpload(data, contentType);
        if (!validation.IsValid)
        {
            throw new UserProfileValidationException(
                validation.Error,
                validation.Message ?? "Invalid avatar upload.");
        }

        Uri targetUri = BuildUri($"api/v1/users/{encodedId}/avatar");
        EnsureSameOrigin(targetUri);

        using var content = new ByteArrayContent(data);
        content.Headers.ContentType = new MediaTypeHeaderValue(validation.NormalizedValue);

        using var request = new HttpRequestMessage(HttpMethod.Put, targetUri)
        {
            Content = content,
        };
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<AvatarUploadResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Deletes the authenticated user's own avatar via <c>DELETE /api/v1/users/{id}/avatar</c>.</summary>
    public async Task DeleteUserAvatarAsync(
        string userId,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeValidatedUserId(userId);
        string rawToken = ExtractBearerToken(bearerToken);
        Uri targetUri = BuildUri($"api/v1/users/{encodedId}/avatar");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Delete, targetUri);
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken, rawToken).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Moderator/admin reset of a target user's bio via <c>DELETE /api/v1/admin/users/{id}/bio</c>.
    /// Requires an explicit moderator/admin bearer token; never falls back to a regular join JWT.
    /// </summary>
    public async Task<AdminResetUserBioResponse> AdminResetUserBioAsync(
        string userId,
        string? reason,
        string adminBearerToken,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeValidatedUserId(userId);
        string rawAdminToken = ExtractBearerToken(adminBearerToken);
        Uri targetUri = BuildUri($"api/v1/admin/users/{encodedId}/bio");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Delete, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawAdminToken);

        string trimmedReason = (reason ?? string.Empty).Trim();
        if (trimmedReason.Length > 0)
        {
            request.Content = JsonContent.Create(new AdminResetUserBioRequest(trimmedReason), options: JsonOptions);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<AdminResetUserBioResponse>(response, cancellationToken, rawAdminToken)
            .ConfigureAwait(false);
    }

    private static string EncodeValidatedUserId(string userId)
    {
        string validated = UserProfileValidation.RequireValidUserId(userId);
        return Uri.EscapeDataString(validated);
    }

    /// <summary>Fetches caller's read cursor and unread count for a channel (<c>GET /api/v1/channels/{id}/read-cursor</c>).</summary>
    public async Task<ReadCursor> GetChannelReadCursorAsync(
        string channelId,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/read-cursor");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<ReadCursor>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Persists caller's channel read cursor monotonically (<c>PUT /api/v1/channels/{id}/read-cursor</c>).</summary>
    public async Task<ReadCursor> PutChannelReadCursorAsync(
        string channelId,
        SetReadCursorRequest request,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (string.IsNullOrWhiteSpace(request.LastReadMessageId))
        {
            throw new ArgumentException("last_read_message_id must not be empty.", nameof(request));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/read-cursor");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Put, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<ReadCursor>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Lists all participants' persisted read cursors for a channel (<c>GET /api/v1/channels/{id}/read-cursors</c>).</summary>
    public async Task<ChannelReadCursorsResponse> GetChannelReadCursorsAsync(
        string channelId,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/read-cursors");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        ChannelReadCursorsResponse payload = await ReadJsonOrThrowAsync<ChannelReadCursorsResponse>(
            response, cancellationToken, rawToken).ConfigureAwait(false);
        return payload.ReadCursors is null ? payload with { ReadCursors = [] } : payload;
    }

    /// <summary>Lists the caller's direct-message conversations sorted by recency (<c>GET /api/v1/direct-messages</c>).</summary>
    public async Task<DirectConversationListResponse> ListDirectConversationsAsync(
        string bearerToken,
        int? limit = null,
        CancellationToken cancellationToken = default)
    {
        string rawToken = ExtractBearerToken(bearerToken);
        string relativePath = limit is int rawLimit
            ? $"api/v1/direct-messages?limit={Math.Clamp(rawLimit, 1, 100)}"
            : "api/v1/direct-messages";
        Uri targetUri = BuildUri(relativePath);
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        DirectConversationListResponse payload = await ReadJsonOrThrowAsync<DirectConversationListResponse>(
            response, cancellationToken, rawToken).ConfigureAwait(false);
        return payload.Conversations is null ? payload with { Conversations = [] } : payload;
    }

    /// <summary>
    /// Posts a 1:1 direct message (<c>POST /api/v1/direct-messages/{identity}</c>).
    /// Rejects <c>mention_all: true</c> client-side before issuing any network request.
    /// </summary>
    public async Task<MessageMutationResponse> SendDirectMessageAsync(
        string peerIdentity,
        CreateMessageRequest request,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (request.MentionAll)
        {
            throw new ArgumentException("mention_all is forbidden in direct messages.", nameof(request));
        }

        if (string.IsNullOrWhiteSpace(request.ClientMsgId))
        {
            throw new ArgumentException("client_msg_id must not be empty.", nameof(request));
        }

        int attachmentCount = request.AttachmentIds?.Count ?? 0;
        if (attachmentCount > AttachmentUploadLimits.MaxAttachmentsPerMessage)
        {
            throw new ArgumentException(
                $"A message may include at most {AttachmentUploadLimits.MaxAttachmentsPerMessage} attachments.",
                nameof(request));
        }

        if (request.AttachmentIds is not null)
        {
            foreach (string id in request.AttachmentIds)
            {
                if (!AttachmentUploadLimits.IsValidAttachmentId(id))
                {
                    throw new ArgumentException($"Invalid attachment ID '{id}'.", nameof(request));
                }
            }
        }

        if (string.IsNullOrWhiteSpace(request.Body) && attachmentCount == 0)
        {
            throw new ArgumentException("Message body or at least one attachment is required.", nameof(request));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageMutationResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>
    /// Edits an existing 1:1 direct message authored by the caller
    /// (<c>PATCH /api/v1/direct-messages/{identity}/messages/{messageId}</c>).
    /// Always sets <c>Cache-Control: no-store</c> and rejects <c>mention_all: true</c> client-side.
    /// </summary>
    public async Task<MessageMutationResponse> UpdateDirectMessageAsync(
        string peerIdentity,
        string messageId,
        UpdateMessageRequest request,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        if (string.IsNullOrWhiteSpace(messageId))
        {
            throw new ArgumentException("Message ID must not be empty.", nameof(messageId));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (request.MentionAll == true)
        {
            throw new ArgumentException("mention_all is forbidden in direct messages.", nameof(request));
        }

        if (request.Body is null)
        {
            throw new ArgumentException("Message body must not be null.", nameof(request));
        }

        if (Encoding.UTF8.GetByteCount(request.Body) > AttachmentUploadLimits.MaxMessageBodyBytes)
        {
            throw new ArgumentException(
                $"Message body exceeds {AttachmentUploadLimits.MaxMessageBodyBytes} UTF-8 bytes.",
                nameof(request));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        string encodedMessageId = Uri.EscapeDataString(messageId.Trim());
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}/messages/{encodedMessageId}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Patch, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageMutationResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Deletes an author's 1:1 direct message as a tombstone (<c>DELETE /api/v1/direct-messages/{identity}/messages/{messageId}</c>).</summary>
    public async Task<MessageDeleteResponse> DeleteDirectMessageAsync(
        string peerIdentity,
        string messageId,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        if (string.IsNullOrWhiteSpace(messageId))
        {
            throw new ArgumentException("Message ID must not be empty.", nameof(messageId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        string encodedMessageId = Uri.EscapeDataString(messageId.Trim());
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}/messages/{encodedMessageId}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Delete, targetUri);
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageDeleteResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Adds an emoji reaction to a 1:1 direct message (<c>PUT /api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}</c>).</summary>
    public Task<MessageReactionResponse> AddDirectMessageReactionAsync(
        string peerIdentity,
        string messageId,
        string emoji,
        string bearerToken,
        CancellationToken cancellationToken = default) =>
        SendDirectMessageReactionAsync(HttpMethod.Put, peerIdentity, messageId, emoji, bearerToken, cancellationToken);

    /// <summary>Removes caller's emoji reaction from a 1:1 direct message (<c>DELETE /api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}</c>).</summary>
    public Task<MessageReactionResponse> RemoveDirectMessageReactionAsync(
        string peerIdentity,
        string messageId,
        string emoji,
        string bearerToken,
        CancellationToken cancellationToken = default) =>
        SendDirectMessageReactionAsync(HttpMethod.Delete, peerIdentity, messageId, emoji, bearerToken, cancellationToken);

    private async Task<MessageReactionResponse> SendDirectMessageReactionAsync(
        HttpMethod method,
        string peerIdentity,
        string messageId,
        string emoji,
        string bearerToken,
        CancellationToken cancellationToken)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        if (string.IsNullOrWhiteSpace(messageId))
        {
            throw new ArgumentException("Message ID must not be empty.", nameof(messageId));
        }

        if (!MessageReactionPolicy.IsValidEmojiInput(emoji, out string normalizedEmoji))
        {
            throw new ArgumentException("Emoji reaction is invalid.", nameof(emoji));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        string encodedMessageId = Uri.EscapeDataString(messageId.Trim());
        string encodedEmoji = Uri.EscapeDataString(normalizedEmoji);
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}/messages/{encodedMessageId}/reactions/{encodedEmoji}");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(method, targetUri);
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MessageReactionResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Lists direct message history with optional <c>self_cursor</c> and <c>peer_cursor</c> (<c>GET /api/v1/direct-messages/{identity}</c>).</summary>
    public async Task<DirectMessageListResponse> ListDirectMessagesAsync(
        string peerIdentity,
        string bearerToken,
        string? before = null,
        int limit = 50,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        int boundedLimit = Math.Clamp(limit, 1, 100);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        string query = string.IsNullOrWhiteSpace(before)
            ? $"limit={boundedLimit}"
            : $"before={Uri.EscapeDataString(before.Trim())}&limit={boundedLimit}";
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}?{query}");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        DirectMessageListResponse payload = await ReadJsonOrThrowAsync<DirectMessageListResponse>(
            response, cancellationToken, rawToken).ConfigureAwait(false);
        return payload.Messages is null ? payload with { Messages = [] } : payload;
    }

    /// <summary>Fetches caller's DM read cursor and peer receipt (<c>GET /api/v1/direct-messages/{identity}/read-cursor</c>).</summary>
    public async Task<DirectReadCursorResponse> GetDirectReadCursorAsync(
        string peerIdentity,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}/read-cursor");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<DirectReadCursorResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Persists caller's DM read cursor monotonically (<c>PUT /api/v1/direct-messages/{identity}/read-cursor</c>).</summary>
    public async Task<DirectReadCursorResponse> PutDirectReadCursorAsync(
        string peerIdentity,
        SetReadCursorRequest request,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (string.IsNullOrWhiteSpace(request.LastReadMessageId))
        {
            throw new ArgumentException("last_read_message_id must not be empty.", nameof(request));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}/read-cursor");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Put, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<DirectReadCursorResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Broadcasts an ephemeral typing indicator in a channel (<c>POST /api/v1/channels/{id}/typing</c>).</summary>
    public async Task<TypingStatusResponse> SetChannelTypingAsync(
        string channelId,
        bool isTyping,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedChannelId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedChannelId}/typing");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(new SetTypingRequest(isTyping), options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<TypingStatusResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>
    /// Sends a strictly private ephemeral typing indicator to a 1:1 DM peer
    /// (<c>POST /api/v1/direct-messages/{identity}/typing</c>). Always sends
    /// <c>Cache-Control: no-store</c> and never logs peer identity or typing state.
    /// </summary>
    public async Task<TypingStatusResponse> SetDirectTypingAsync(
        string peerIdentity,
        bool isTyping,
        string bearerToken,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            throw new ArgumentException("Peer identity must not be empty.", nameof(peerIdentity));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedPeer = Uri.EscapeDataString(peerIdentity.Trim());
        Uri targetUri = BuildUri($"api/v1/direct-messages/{encodedPeer}/typing");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(new SetTypingRequest(isTyping), options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<TypingStatusResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>Lists sanitized live streams for a channel via <c>GET /api/v1/channels/{id}/live</c>.</summary>
    public async Task<ChannelLiveResponse> GetChannelLiveStreamsAsync(
        string channelId,
        string? bearerToken = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/live");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Get, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        string? rawToken = null;
        if (!string.IsNullOrWhiteSpace(bearerToken))
        {
            rawToken = ExtractBearerToken(bearerToken);
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<ChannelLiveResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>
    /// Creates a self-service WHIP live stream ingress endpoint via <c>POST /api/v1/channels/{id}/live/whip</c>.
    /// Requires a Bearer join JWT matching the channel room. The returned <c>stream_key</c> is a one-time secret
    /// and is never logged or echoed in errors.
    /// </summary>
    public async Task<CreateWhipIngressResponse> CreateWhipIngressAsync(
        string channelId,
        string bearerToken,
        CreateWhipIngressRequest? request = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        CreateWhipIngressRequest payload = request ?? new CreateWhipIngressRequest();
        if (!LiveStageConstants.IsValidWhipTitle(payload.Title))
        {
            throw new ArgumentException(
                $"WHIP stream title must not exceed {LiveStageConstants.MaxWhipTitleRunes} characters.",
                nameof(request));
        }

        if (payload.Preset is not null && !LiveStageConstants.IsValidWhipPreset(payload.Preset))
        {
            throw new MumboApiException(
                HttpStatusCode.BadRequest,
                "invalid_live_preset",
                "Preset must be one of bypass, 720p30, or 1080p60.");
        }

        string encodedId = Uri.EscapeDataString(channelId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedId}/live/whip");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(payload, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<CreateWhipIngressResponse>(
            response, cancellationToken, rawToken, payload.Password)
            .ConfigureAwait(false);
    }

    /// <summary>Deletes a channel-scoped WHIP ingress endpoint via <c>DELETE /api/v1/channels/{id}/live/whip/{ingressID}</c>.</summary>
    public async Task<DeleteWhipIngressResponse> DeleteWhipIngressAsync(
        string channelId,
        string bearerToken,
        string ingressId,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        if (string.IsNullOrWhiteSpace(ingressId))
        {
            throw new ArgumentException("Ingress ID must not be empty.", nameof(ingressId));
        }

        string rawToken = ExtractBearerToken(bearerToken);
        string encodedChannelId = Uri.EscapeDataString(channelId.Trim());
        string encodedIngressId = Uri.EscapeDataString(ingressId.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedChannelId}/live/whip/{encodedIngressId}");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Delete, targetUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<DeleteWhipIngressResponse>(response, cancellationToken, rawToken)
            .ConfigureAwait(false);
    }

    /// <summary>
    /// Moves a live participant between channels using the ACL-authorized endpoint
    /// <c>POST /api/v1/channels/{id}/participants/{identity}/move</c>.
    /// Authenticates strictly via <c>Authorization: Bearer &lt;joinJwt&gt;</c> header.
    /// Never sends caller identity via headers, query parameters, or request body.
    /// Never logs or exposes <c>password</c> or bearer tokens in errors.
    /// </summary>
    public async Task<MoveChannelParticipantResponse> MoveChannelParticipantAsync(
        string sourceChannelId,
        string identity,
        MoveChannelParticipantRequest request,
        string joinJwt,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(sourceChannelId))
        {
            throw new ArgumentException("Source channel ID must not be empty.", nameof(sourceChannelId));
        }

        if (string.IsNullOrWhiteSpace(identity))
        {
            throw new ArgumentException("Participant identity must not be empty.", nameof(identity));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (string.IsNullOrWhiteSpace(request.TargetChannelId))
        {
            throw new ArgumentException("Target channel ID must not be empty.", nameof(request));
        }

        string rawToken = ExtractBearerToken(joinJwt);
        string encodedChannelId = Uri.EscapeDataString(sourceChannelId.Trim());
        string encodedIdentity = Uri.EscapeDataString(identity.Trim());
        Uri targetUri = BuildUri($"api/v1/channels/{encodedChannelId}/participants/{encodedIdentity}/move");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawToken);

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MoveChannelParticipantResponse>(
            response, cancellationToken, rawToken, request.Password)
            .ConfigureAwait(false);
    }

    /// <summary>
    /// Moves a live participant between channels using the moderator endpoint
    /// <c>POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move</c>.
    /// Used as fallback when a moderator lacks an active join JWT or receives <c>403 move_permission_denied</c>.
    /// </summary>
    public async Task<MoveChannelParticipantResponse> AdminMoveParticipantAsync(
        string roomName,
        string identity,
        AdminMoveRequest request,
        string? adminBearerToken = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(roomName))
        {
            throw new ArgumentException("Room name must not be empty.", nameof(roomName));
        }

        if (string.IsNullOrWhiteSpace(identity))
        {
            throw new ArgumentException("Participant identity must not be empty.", nameof(identity));
        }

        ArgumentNullException.ThrowIfNull(request);
        if (string.IsNullOrWhiteSpace(request.TargetChannelId))
        {
            throw new ArgumentException("Target channel ID must not be empty.", nameof(request));
        }

        string encodedRoom = Uri.EscapeDataString(roomName.Trim());
        string encodedIdentity = Uri.EscapeDataString(identity.Trim());
        Uri targetUri = BuildUri($"api/v1/admin/rooms/{encodedRoom}/participants/{encodedIdentity}/move");
        EnsureSameOrigin(targetUri);

        using var httpRequest = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(request, options: JsonOptions),
        };
        httpRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        httpRequest.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };

        string? rawAdminToken = null;
        if (!string.IsNullOrWhiteSpace(adminBearerToken))
        {
            rawAdminToken = ExtractBearerToken(adminBearerToken);
            httpRequest.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawAdminToken);
        }

        string? safeCsrf = null;
        if (!string.IsNullOrWhiteSpace(csrfToken))
        {
            safeCsrf = SanitizeHeaderValue(csrfToken);
            httpRequest.Headers.TryAddWithoutValidation("X-CSRF-Token", safeCsrf);
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<MoveChannelParticipantResponse>(
            response, cancellationToken, rawAdminToken, safeCsrf)
            .ConfigureAwait(false);
    }

    private void EnsureSameOrigin(Uri targetUri)
    {
        if (Uri.Compare(
                _baseUri,
                targetUri,
                UriComponents.SchemeAndServer,
                UriFormat.Unescaped,
                StringComparison.OrdinalIgnoreCase) != 0)
        {
            throw new InvalidOperationException("Refusing to send request to a different server origin.");
        }
    }

    private static string ExtractBearerToken(string bearerToken)
    {
        string trimmed = (bearerToken ?? string.Empty).Trim();
        if (trimmed.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = trimmed["Bearer ".Length..].Trim();
        }

        if (trimmed.Length == 0 || trimmed.Contains('\r') || trimmed.Contains('\n'))
        {
            throw new MumboApiException(
                HttpStatusCode.Unauthorized,
                "unauthorized",
                "A valid bearer join token is required.");
        }

        return trimmed;
    }

    private static string SanitizeUploadFileName(string? fileName)
    {
        string baseName = string.IsNullOrWhiteSpace(fileName) ? "image.jpg" : Path.GetFileName(fileName);
        var chars = new char[baseName.Length];
        int count = 0;
        foreach (char c in baseName)
        {
            if (c is '"' or '\r' or '\n' or '/' or '\\')
            {
                chars[count++] = '_';
            }
            else if (!char.IsControl(c))
            {
                chars[count++] = c;
            }
        }

        string cleaned = new string(chars, 0, count).Trim();
        return cleaned.Length > 0 ? cleaned : "image.jpg";
    }

    private static string SanitizeHeaderValue(string value) =>
        value.Replace("\r", string.Empty, StringComparison.Ordinal)
            .Replace("\n", string.Empty, StringComparison.Ordinal)
            .Trim();

    private static string? ReadETag(HttpResponseMessage response)
    {
        if (response.Headers.ETag is { } parsed)
        {
            return parsed.ToString();
        }

        return response.Headers.TryGetValues("ETag", out IEnumerable<string>? values)
            ? values.FirstOrDefault()?.Trim()
            : null;
    }

    private static async Task<byte[]> ReadBoundedBytesAsync(
        HttpContent content,
        int maxBytes,
        CancellationToken cancellationToken)
    {
        await using Stream stream = await content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
        using var output = new MemoryStream();
        byte[] buffer = new byte[16 * 1024];
        long total = 0;

        while (true)
        {
            int read = await stream.ReadAsync(buffer, cancellationToken).ConfigureAwait(false);
            if (read == 0)
            {
                break;
            }

            total += read;
            if (total > maxBytes)
            {
                throw new MumboApiException(
                    HttpStatusCode.RequestEntityTooLarge,
                    "payload_too_large",
                    $"Attachment download exceeds maximum allowed size of {AttachmentUploadLimits.FormatFileSize(maxBytes)}.");
            }

            output.Write(buffer, 0, read);
        }

        return output.ToArray();
    }

    private static MumboApiException RedactApiExceptionJwt(MumboApiException ex, string? secretToken)
    {
        string prefix = $"Mumbo API error ({(int)ex.StatusCode} {ex.ErrorCode}): ";
        string detail = ex.Message.StartsWith(prefix, StringComparison.Ordinal)
            ? ex.Message[prefix.Length..]
            : ex.Message;
        string redacted = RedactToken(detail, secretToken);
        return new MumboApiException(ex.StatusCode, ex.ErrorCode, ChannelSwitchStatus.SanitizeError(redacted));
    }

    private static string RedactToken(string text, string? secretToken, string? extraSecret = null)
    {
        string result = text;
        if (!string.IsNullOrEmpty(result) && !string.IsNullOrEmpty(secretToken))
        {
            result = result.Replace(secretToken, "[REDACTED]", StringComparison.Ordinal);
        }

        if (!string.IsNullOrEmpty(result) && !string.IsNullOrEmpty(extraSecret))
        {
            result = result.Replace(extraSecret, "[REDACTED]", StringComparison.Ordinal);
        }

        return result;
    }

    private Uri BuildUri(string relativePath) => new(_baseUri, relativePath);

    private static string NormalizeBaseUrl(string baseUrl)
    {
        string trimmed = (baseUrl ?? string.Empty).Trim();
        return trimmed.EndsWith('/') ? trimmed : trimmed + "/";
    }

    private static async Task<T> ReadJsonOrThrowAsync<T>(
        HttpResponseMessage response,
        CancellationToken cancellationToken,
        string? redactedToken = null,
        string? extraSecret = null)
    {
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken, redactedToken, extraSecret).ConfigureAwait(false);
        }

        T? value = await response.Content.ReadFromJsonAsync<T>(JsonOptions, cancellationToken)
            .ConfigureAwait(false);
        return value ?? throw new InvalidOperationException(
            $"Server returned empty JSON body for {typeof(T).Name}.");
    }

    private static TimeSpan? ParseRetryAfter(HttpResponseMessage response)
    {
        RetryConditionHeaderValue? header = response.Headers.RetryAfter;
        if (header is null)
        {
            return null;
        }

        if (header.Delta is TimeSpan delta)
        {
            return delta > TimeSpan.Zero ? delta : TimeSpan.Zero;
        }

        if (header.Date is DateTimeOffset date)
        {
            TimeSpan remaining = date - DateTimeOffset.UtcNow;
            return remaining > TimeSpan.Zero ? remaining : TimeSpan.Zero;
        }

        return null;
    }

    private static async Task<MumboApiException> BuildApiExceptionAsync(
        HttpResponseMessage response,
        CancellationToken cancellationToken,
        string? redactedToken = null,
        string? extraSecret = null)
    {
        TimeSpan? retryAfter = ParseRetryAfter(response);
        string body = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            ApiErrorEnvelope? envelope = JsonSerializer.Deserialize<ApiErrorEnvelope>(body, JsonOptions);
            if (envelope?.Error is not null)
            {
                return new MumboApiException(
                    response.StatusCode,
                    envelope.Error.Code,
                    RedactToken(envelope.Error.Message, redactedToken, extraSecret),
                    retryAfter);
            }
        }
        catch (JsonException)
        {
            // Fall through to generic HTTP error message.
        }

        string fallback = string.IsNullOrWhiteSpace(body) ? response.ReasonPhrase ?? "Request failed" : body;
        return new MumboApiException(
            response.StatusCode,
            "http_error",
            RedactToken(fallback, redactedToken, extraSecret),
            retryAfter);
    }

    #region Moderation Console Admin API

    /// <summary>
    /// Validates an operator token via <c>POST /api/v1/admin/auth/login</c> and returns session metadata.
    /// Never persists or logs the token, and redacts it from all error messages.
    /// </summary>
    public async Task<AdminSessionResponse> AdminLoginAsync(
        string adminToken,
        CancellationToken cancellationToken = default)
    {
        string rawAdminToken = RequireAdminBearerToken(adminToken);
        Uri targetUri = BuildUri("api/v1/admin/auth/login");
        EnsureSameOrigin(targetUri);

        using var request = new HttpRequestMessage(HttpMethod.Post, targetUri)
        {
            Content = JsonContent.Create(new AdminLoginRequest(rawAdminToken), options: JsonOptions),
        };
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };

        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadAdminJsonOrThrowAsync<AdminSessionResponse>(
            response, cancellationToken, rawAdminToken, extraSecret: null).ConfigureAwait(false);
    }

    /// <summary>Terminates an operator session via <c>POST /api/v1/admin/auth/logout</c>.</summary>
    public async Task AdminLogoutAsync(
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default) =>
        await SendAdminNoContentAsync(
            HttpMethod.Post,
            "api/v1/admin/auth/logout",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken,
            cancellationToken).ConfigureAwait(false);

    /// <summary>Returns the current operator session via <c>GET /api/v1/admin/auth/me</c>.</summary>
    public Task<AdminSessionResponse> AdminGetSessionMeAsync(
        string adminToken,
        CancellationToken cancellationToken = default) =>
        SendAdminJsonAsync<AdminSessionResponse>(
            HttpMethod.Get,
            "api/v1/admin/auth/me",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken);

    /// <summary>Lists registered distributed media nodes (redacted) via <c>GET /api/v1/admin/nodes</c>.</summary>
    public Task<MediaNodeListResponse> AdminListMediaNodesAsync(
        string adminToken,
        CancellationToken cancellationToken = default) =>
        SendAdminJsonAsync<MediaNodeListResponse>(
            HttpMethod.Get,
            "api/v1/admin/nodes",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken);

    /// <summary>Atomically updates channel metadata or node routing via <c>PATCH /api/v1/admin/channels/{id}</c>.</summary>
    public async Task<Channel> AdminUpdateChannelAsync(
        string channelId,
        UpdateChannelRequest request,
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        string encodedId = EncodeAdminSegment(channelId, nameof(channelId));
        string rawAdminToken = RequireAdminBearerToken(adminToken);
        using HttpRequestMessage httpRequest = CreateAdminRequest(
            HttpMethod.Patch,
            $"api/v1/admin/channels/{encodedId}",
            rawAdminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion: null,
            csrfToken,
            out string? safeCsrf);
        using HttpResponseMessage response = await _httpClient.SendAsync(httpRequest, cancellationToken)
            .ConfigureAwait(false);
        try
        {
            return await ReadAdminJsonOrThrowAsync<Channel>(response, cancellationToken, rawAdminToken, safeCsrf)
                .ConfigureAwait(false);
        }
        catch (MumboApiException ex)
        {
            string redacted = RedactToken(ex.Message, rawAdminToken, request.Password);
            throw new MumboApiException(ex.StatusCode, ex.ErrorCode, ChannelSwitchStatus.SanitizeError(redacted));
        }
    }

    /// <summary>Lists rooms via <c>GET /api/v1/admin/rooms</c>.</summary>
    public Task<AdminRoomsResponse> AdminListRoomsAsync(
        string adminToken,
        CancellationToken cancellationToken = default) =>
        SendAdminJsonAsync<AdminRoomsResponse>(
            HttpMethod.Get,
            "api/v1/admin/rooms",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken);

    /// <summary>Lists live participants in a room via <c>GET /api/v1/admin/rooms/{roomName}/participants</c>.</summary>
    public Task<AdminRoomParticipantsResponse> AdminListRoomParticipantsAsync(
        string roomName,
        string adminToken,
        CancellationToken cancellationToken = default)
    {
        string encodedRoom = EncodeAdminSegment(roomName, nameof(roomName));
        return SendAdminJsonAsync<AdminRoomParticipantsResponse>(
            HttpMethod.Get,
            $"api/v1/admin/rooms/{encodedRoom}/participants",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken);
    }

    /// <summary>Kicks a participant via <c>POST /api/v1/admin/rooms/{roomName}/participants/{identity}/kick</c>.</summary>
    public Task<AdminModerationResponse> AdminKickParticipantAsync(
        string roomName,
        string identity,
        string? reason,
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        string encodedRoom = EncodeAdminSegment(roomName, nameof(roomName));
        string encodedIdentity = EncodeAdminSegment(identity, nameof(identity));
        string? trimmedReason = string.IsNullOrWhiteSpace(reason) ? null : reason.Trim();
        return SendAdminJsonAsync<AdminModerationResponse>(
            HttpMethod.Post,
            $"api/v1/admin/rooms/{encodedRoom}/participants/{encodedIdentity}/kick",
            adminToken,
            JsonContent.Create(new AdminKickRequest(trimmedReason), options: JsonOptions),
            ifMatchVersion: null,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Server-mutes or unmutes a participant via <c>POST /api/v1/admin/rooms/{roomName}/participants/{identity}/mute</c>.</summary>
    public Task<AdminModerationResponse> AdminMuteParticipantAsync(
        string roomName,
        string identity,
        bool muted,
        string? reason,
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        string encodedRoom = EncodeAdminSegment(roomName, nameof(roomName));
        string encodedIdentity = EncodeAdminSegment(identity, nameof(identity));
        string? trimmedReason = string.IsNullOrWhiteSpace(reason) ? null : reason.Trim();
        return SendAdminJsonAsync<AdminModerationResponse>(
            HttpMethod.Post,
            $"api/v1/admin/rooms/{encodedRoom}/participants/{encodedIdentity}/mute",
            adminToken,
            JsonContent.Create(new AdminMuteRequest(muted, trimmedReason), options: JsonOptions),
            ifMatchVersion: null,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Server-deafens or undeafens a participant via <c>POST /api/v1/admin/rooms/{roomName}/participants/{identity}/deafen</c>.</summary>
    public Task<AdminModerationResponse> AdminDeafenParticipantAsync(
        string roomName,
        string identity,
        bool deafened,
        string? reason,
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        string encodedRoom = EncodeAdminSegment(roomName, nameof(roomName));
        string encodedIdentity = EncodeAdminSegment(identity, nameof(identity));
        string? trimmedReason = string.IsNullOrWhiteSpace(reason) ? null : reason.Trim();
        return SendAdminJsonAsync<AdminModerationResponse>(
            HttpMethod.Post,
            $"api/v1/admin/rooms/{encodedRoom}/participants/{encodedIdentity}/deafen",
            adminToken,
            JsonContent.Create(new AdminDeafenRequest(deafened, trimmedReason), options: JsonOptions),
            ifMatchVersion: null,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Lists ban rules via <c>GET /api/v1/admin/bans</c>.</summary>
    public async Task<IReadOnlyList<AdminBan>> AdminListBansAsync(
        string adminToken,
        bool includeExpired = false,
        CancellationToken cancellationToken = default)
    {
        string path = includeExpired ? "api/v1/admin/bans?include_expired=true" : "api/v1/admin/bans";
        AdminBanListResponse response = await SendAdminJsonAsync<AdminBanListResponse>(
            HttpMethod.Get,
            path,
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken).ConfigureAwait(false);
        return response.Bans ?? [];
    }

    /// <summary>Creates a ban rule via <c>POST /api/v1/admin/bans</c>.</summary>
    public Task<AdminBan> AdminCreateBanAsync(
        AdminCreateBanRequest request,
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        return SendAdminJsonAsync<AdminBan>(
            HttpMethod.Post,
            "api/v1/admin/bans",
            adminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion: null,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Updates a ban rule via <c>PATCH /api/v1/admin/bans/{id}</c> with optional <c>If-Match</c>.</summary>
    public Task<AdminBan> AdminUpdateBanAsync(
        string banId,
        AdminUpdateBanRequest request,
        string adminToken,
        long? ifMatchVersion = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        string encodedId = EncodeAdminSegment(banId, nameof(banId));
        return SendAdminJsonAsync<AdminBan>(
            HttpMethod.Patch,
            $"api/v1/admin/bans/{encodedId}",
            adminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Deletes (unbans) a ban rule via <c>DELETE /api/v1/admin/bans/{id}</c> with optional <c>If-Match</c>.</summary>
    public Task AdminDeleteBanAsync(
        string banId,
        string adminToken,
        long? ifMatchVersion = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeAdminSegment(banId, nameof(banId));
        return SendAdminNoContentAsync(
            HttpMethod.Delete,
            $"api/v1/admin/bans/{encodedId}",
            adminToken,
            content: null,
            ifMatchVersion,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Lists registered users via <c>GET /api/v1/admin/users</c>.</summary>
    public Task<RegisteredUserListResponse> AdminListUsersAsync(
        string adminToken,
        string? query = null,
        string? role = null,
        string? status = null,
        int limit = 100,
        int offset = 0,
        CancellationToken cancellationToken = default)
    {
        var queryItems = new List<string>
        {
            $"limit={Math.Clamp(limit, 1, 200)}",
            $"offset={Math.Max(0, offset)}",
        };
        if (!string.IsNullOrWhiteSpace(query))
        {
            queryItems.Add($"q={Uri.EscapeDataString(query.Trim())}");
        }

        if (!string.IsNullOrWhiteSpace(role))
        {
            queryItems.Add($"role={Uri.EscapeDataString(role.Trim())}");
        }

        string? normalizedStatus = RegisteredUserStatusValues.Normalize(status);
        if (normalizedStatus is not null)
        {
            queryItems.Add($"status={Uri.EscapeDataString(normalizedStatus)}");
        }

        return SendAdminJsonAsync<RegisteredUserListResponse>(
            HttpMethod.Get,
            $"api/v1/admin/users?{string.Join('&', queryItems)}",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken);
    }

    /// <summary>Creates a registered user via <c>POST /api/v1/admin/users</c>.</summary>
    public Task<RegisteredUser> AdminCreateUserAsync(
        CreateRegisteredUserRequest request,
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        return SendAdminJsonAsync<RegisteredUser>(
            HttpMethod.Post,
            "api/v1/admin/users",
            adminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion: null,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Updates a registered user via <c>PATCH /api/v1/admin/users/{userId}</c> with optional <c>If-Match</c>.</summary>
    public Task<RegisteredUserMutationResponse> AdminUpdateUserAsync(
        string userId,
        UpdateRegisteredUserRequest request,
        string adminToken,
        long? ifMatchVersion = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        string encodedId = EncodeAdminSegment(userId, nameof(userId));
        return SendAdminJsonAsync<RegisteredUserMutationResponse>(
            HttpMethod.Patch,
            $"api/v1/admin/users/{encodedId}",
            adminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Deletes a registered user via <c>DELETE /api/v1/admin/users/{userId}</c> with optional <c>If-Match</c>.</summary>
    public Task<DeleteRegisteredUserResponse> AdminDeleteUserAsync(
        string userId,
        string adminToken,
        long? ifMatchVersion = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeAdminSegment(userId, nameof(userId));
        return SendAdminJsonAsync<DeleteRegisteredUserResponse>(
            HttpMethod.Delete,
            $"api/v1/admin/users/{encodedId}",
            adminToken,
            content: null,
            ifMatchVersion,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Lists hierarchical RBAC roles via <c>GET /api/v1/admin/roles</c>.</summary>
    public async Task<IReadOnlyList<RbacRole>> AdminListRolesAsync(
        string adminToken,
        CancellationToken cancellationToken = default)
    {
        RbacRoleListResponse response = await SendAdminJsonAsync<RbacRoleListResponse>(
            HttpMethod.Get,
            "api/v1/admin/roles",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken).ConfigureAwait(false);
        return response.Roles ?? [];
    }

    /// <summary>Creates a hierarchical RBAC role via <c>POST /api/v1/admin/roles</c>.</summary>
    public Task<RbacRole> AdminCreateRoleAsync(
        CreateRbacRoleRequest request,
        string adminToken,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        return SendAdminJsonAsync<RbacRole>(
            HttpMethod.Post,
            "api/v1/admin/roles",
            adminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion: null,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Updates a hierarchical RBAC role via <c>PATCH /api/v1/admin/roles/{roleId}</c> with optional <c>If-Match</c>.</summary>
    public Task<RbacRoleMutationResponse> AdminUpdateRoleAsync(
        string roleId,
        UpdateRbacRoleRequest request,
        string adminToken,
        long? ifMatchVersion = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        string encodedId = EncodeAdminSegment(roleId, nameof(roleId));
        return SendAdminJsonAsync<RbacRoleMutationResponse>(
            HttpMethod.Patch,
            $"api/v1/admin/roles/{encodedId}",
            adminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Deletes a hierarchical RBAC role via <c>DELETE /api/v1/admin/roles/{roleId}</c> with optional <c>If-Match</c>.</summary>
    public Task<DeleteRbacRoleResponse> AdminDeleteRoleAsync(
        string roleId,
        string adminToken,
        long? ifMatchVersion = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeAdminSegment(roleId, nameof(roleId));
        return SendAdminJsonAsync<DeleteRbacRoleResponse>(
            HttpMethod.Delete,
            $"api/v1/admin/roles/{encodedId}",
            adminToken,
            content: null,
            ifMatchVersion,
            csrfToken,
            cancellationToken);
    }

    /// <summary>Gets channel role overrides (ACL) via <c>GET /api/v1/admin/channels/{id}/role-overrides</c>.</summary>
    public Task<ChannelRoleOverridesResponse> AdminGetChannelRoleOverridesAsync(
        string channelId,
        string adminToken,
        CancellationToken cancellationToken = default)
    {
        string encodedId = EncodeAdminSegment(channelId, nameof(channelId));
        return SendAdminJsonAsync<ChannelRoleOverridesResponse>(
            HttpMethod.Get,
            $"api/v1/admin/channels/{encodedId}/role-overrides",
            adminToken,
            content: null,
            ifMatchVersion: null,
            csrfToken: null,
            cancellationToken);
    }

    /// <summary>Replaces channel role overrides (ACL) via <c>PUT /api/v1/admin/channels/{id}/role-overrides</c> with optional <c>If-Match</c>.</summary>
    public Task<PutChannelRoleOverridesResponse> AdminPutChannelRoleOverridesAsync(
        string channelId,
        PutChannelRoleOverridesRequest request,
        string adminToken,
        long? ifMatchVersion = null,
        string? csrfToken = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        string encodedId = EncodeAdminSegment(channelId, nameof(channelId));
        return SendAdminJsonAsync<PutChannelRoleOverridesResponse>(
            HttpMethod.Put,
            $"api/v1/admin/channels/{encodedId}/role-overrides",
            adminToken,
            JsonContent.Create(request, options: JsonOptions),
            ifMatchVersion,
            csrfToken,
            cancellationToken);
    }

    private static string RequireAdminBearerToken(string? adminToken)
    {
        string trimmed = (adminToken ?? string.Empty).Trim();
        if (trimmed.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = trimmed["Bearer ".Length..].Trim();
        }
        else if (string.Equals(trimmed, "Bearer", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = string.Empty;
        }

        if (trimmed.Length == 0 || trimmed.Any(c => char.IsWhiteSpace(c) || char.IsControl(c)))
        {
            throw new MumboApiException(
                HttpStatusCode.Unauthorized,
                "unauthorized",
                "An explicit admin or moderator bearer token is required.");
        }

        return trimmed;
    }

    private static string EncodeAdminSegment(string raw, string paramName)
    {
        string validated = ModerationErrorFormatter.ValidatePathSegment(raw, paramName);
        return Uri.EscapeDataString(validated);
    }

    private HttpRequestMessage CreateAdminRequest(
        HttpMethod method,
        string relativePath,
        string rawAdminToken,
        HttpContent? content,
        long? ifMatchVersion,
        string? csrfToken,
        out string? safeCsrf)
    {
        Uri targetUri = BuildUri(relativePath);
        EnsureSameOrigin(targetUri);

        var request = new HttpRequestMessage(method, targetUri)
        {
            Content = content,
        };
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", rawAdminToken);

        if (ifMatchVersion is long ver && ver > 0)
        {
            request.Headers.TryAddWithoutValidation("If-Match", ModerationErrorFormatter.FormatStrongETag(ver));
        }

        safeCsrf = null;
        if (!string.IsNullOrWhiteSpace(csrfToken))
        {
            safeCsrf = SanitizeHeaderValue(csrfToken);
            if (safeCsrf.Length > 0)
            {
                request.Headers.TryAddWithoutValidation("X-CSRF-Token", safeCsrf);
            }
        }

        return request;
    }

    private async Task<T> SendAdminJsonAsync<T>(
        HttpMethod method,
        string relativePath,
        string adminToken,
        HttpContent? content,
        long? ifMatchVersion,
        string? csrfToken,
        CancellationToken cancellationToken)
    {
        string rawAdminToken = RequireAdminBearerToken(adminToken);
        using HttpRequestMessage request = CreateAdminRequest(
            method, relativePath, rawAdminToken, content, ifMatchVersion, csrfToken, out string? safeCsrf);
        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        return await ReadAdminJsonOrThrowAsync<T>(response, cancellationToken, rawAdminToken, safeCsrf)
            .ConfigureAwait(false);
    }

    private async Task SendAdminNoContentAsync(
        HttpMethod method,
        string relativePath,
        string adminToken,
        HttpContent? content,
        long? ifMatchVersion,
        string? csrfToken,
        CancellationToken cancellationToken)
    {
        string rawAdminToken = RequireAdminBearerToken(adminToken);
        using HttpRequestMessage request = CreateAdminRequest(
            method, relativePath, rawAdminToken, content, ifMatchVersion, csrfToken, out string? safeCsrf);
        using HttpResponseMessage response = await _httpClient.SendAsync(request, cancellationToken)
            .ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildAdminApiExceptionAsync(response, cancellationToken, rawAdminToken, safeCsrf)
                .ConfigureAwait(false);
        }
    }

    private static async Task<T> ReadAdminJsonOrThrowAsync<T>(
        HttpResponseMessage response,
        CancellationToken cancellationToken,
        string? redactedToken,
        string? extraSecret)
    {
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildAdminApiExceptionAsync(response, cancellationToken, redactedToken, extraSecret)
                .ConfigureAwait(false);
        }

        T? value = await response.Content.ReadFromJsonAsync<T>(JsonOptions, cancellationToken)
            .ConfigureAwait(false);
        return value ?? throw new InvalidOperationException(
            $"Server returned empty JSON body for {typeof(T).Name}.");
    }

    private static async Task<MumboApiException> BuildAdminApiExceptionAsync(
        HttpResponseMessage response,
        CancellationToken cancellationToken,
        string? redactedToken,
        string? extraSecret)
    {
        MumboApiException raw = await BuildApiExceptionAsync(response, cancellationToken, redactedToken, extraSecret)
            .ConfigureAwait(false);
        string safeMessage = ModerationErrorFormatter.RedactTokens(raw.Message, redactedToken, extraSecret);
        return new MumboApiException(raw.StatusCode, raw.ErrorCode, safeMessage);
    }

    #endregion
}
