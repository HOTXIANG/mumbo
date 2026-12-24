using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Exception raised when the Mumbo control plane returns a non-success HTTP response.
/// </summary>
public sealed class MumboApiException : Exception
{
    public MumboApiException(HttpStatusCode statusCode, string code, string message)
        : base($"Mumbo API error ({(int)statusCode} {code}): {message}")
    {
        StatusCode = statusCode;
        ErrorCode = code;
    }

    public HttpStatusCode StatusCode { get; }

    public string ErrorCode { get; }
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

    private readonly HttpClient _httpClient;
    private readonly Uri _baseUri;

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

    public async Task<HealthResponse> GetHealthAsync(CancellationToken cancellationToken = default)
    {
        using HttpResponseMessage response = await _httpClient.GetAsync(
            BuildUri("healthz"), cancellationToken).ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<HealthResponse>(response, cancellationToken).ConfigureAwait(false);
    }

    public async Task<ServerInfo> GetServerInfoAsync(CancellationToken cancellationToken = default)
    {
        using HttpResponseMessage response = await _httpClient.GetAsync(
            BuildUri("api/v1/server"), cancellationToken).ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<ServerInfo>(response, cancellationToken).ConfigureAwait(false);
    }

    public async Task<IReadOnlyList<Channel>> ListChannelsAsync(CancellationToken cancellationToken = default)
    {
        using HttpResponseMessage response = await _httpClient.GetAsync(
            BuildUri("api/v1/channels"), cancellationToken).ConfigureAwait(false);
        ChannelsResponse payload = await ReadJsonOrThrowAsync<ChannelsResponse>(response, cancellationToken)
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
    /// Yields <see cref="ServerEvent"/> instances for channel mutations, presence updates, and <c>lag</c> notifications.
    /// </summary>
    public async IAsyncEnumerable<ServerEvent> StreamEventsAsync(
        string? lastEventId = null,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, BuildUri("api/v1/events"));
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("text/event-stream"));
        if (!string.IsNullOrWhiteSpace(lastEventId))
        {
            request.Headers.TryAddWithoutValidation("Last-Event-ID", lastEventId.Trim());
        }

        using HttpResponseMessage response = await _httpClient.SendAsync(
            request,
            HttpCompletionOption.ResponseHeadersRead,
            cancellationToken).ConfigureAwait(false);
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken).ConfigureAwait(false);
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

        ulong? resolvedId = decoded.Id;
        if (resolvedId is null && ulong.TryParse(eventId, out ulong parsedId))
        {
            resolvedId = parsedId;
        }

        result = decoded with { Id = resolvedId, Type = resolvedType };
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
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(request);
        string encodedId = Uri.EscapeDataString(channelId);
        using HttpResponseMessage response = await _httpClient.PostAsJsonAsync(
            BuildUri($"api/v1/channels/{encodedId}/token"), request, JsonOptions, cancellationToken)
            .ConfigureAwait(false);
        return await ReadJsonOrThrowAsync<JoinTokenResponse>(response, cancellationToken).ConfigureAwait(false);
    }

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

    private Uri BuildUri(string relativePath) => new(_baseUri, relativePath);

    private static string NormalizeBaseUrl(string baseUrl)
    {
        string trimmed = (baseUrl ?? string.Empty).Trim();
        return trimmed.EndsWith('/') ? trimmed : trimmed + "/";
    }

    private static async Task<T> ReadJsonOrThrowAsync<T>(
        HttpResponseMessage response,
        CancellationToken cancellationToken)
    {
        if (!response.IsSuccessStatusCode)
        {
            throw await BuildApiExceptionAsync(response, cancellationToken).ConfigureAwait(false);
        }

        T? value = await response.Content.ReadFromJsonAsync<T>(JsonOptions, cancellationToken)
            .ConfigureAwait(false);
        return value ?? throw new InvalidOperationException(
            $"Server returned empty JSON body for {typeof(T).Name}.");
    }

    private static async Task<MumboApiException> BuildApiExceptionAsync(
        HttpResponseMessage response,
        CancellationToken cancellationToken)
    {
        string body = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            ApiErrorEnvelope? envelope = JsonSerializer.Deserialize<ApiErrorEnvelope>(body, JsonOptions);
            if (envelope?.Error is not null)
            {
                return new MumboApiException(response.StatusCode, envelope.Error.Code, envelope.Error.Message);
            }
        }
        catch (JsonException)
        {
            // Fall through to generic HTTP error message.
        }

        string fallback = string.IsNullOrWhiteSpace(body) ? response.ReasonPhrase ?? "Request failed" : body;
        return new MumboApiException(response.StatusCode, "http_error", fallback);
    }
}
