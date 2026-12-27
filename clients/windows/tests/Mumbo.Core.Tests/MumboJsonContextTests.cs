using System.Reflection;
using System.Text.Json;
using System.Text.Json.Serialization;
using Mumbo.Core.Interop;
using Mumbo.Core.Serialization;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

/// <summary>
/// The published Windows app has no reflection-based JSON, so an unregistered type fails only at run time.
/// </summary>
public sealed class MumboJsonContextTests
{
    [Fact]
    public void EveryApiClientRequestAndResponseIsRegistered()
    {
        var types = new HashSet<Type>();
        foreach (MethodInfo method in typeof(MumboApiClient).GetMethods(BindingFlags.Public | BindingFlags.Instance))
        {
            types.UnionWith(method.GetParameters().Select(p => p.ParameterType).Where(HasJsonNames));
            if (method.ReturnType.IsGenericType && method.ReturnType.GetGenericTypeDefinition() == typeof(Task<>))
            {
                Type result = method.ReturnType.GetGenericArguments()[0];
                types.UnionWith((result.IsGenericType ? result.GetGenericArguments() : [result]).Where(HasJsonNames));
            }
        }

        Assert.True(types.Count > 30, $"Only {types.Count} API types were found.");
        Assert.Empty(types.Where(t => MumboJsonContext.Default.GetTypeInfo(t) is null).Select(t => t.Name));
    }

    [Fact]
    public void NativePayloadsKeepTheirWireNames()
    {
        string connect = JsonSerializer.Serialize(
            new NativeConnectPayload(
                "ws://localhost", "t", "c", "r", "i", null,
                new NativeConnectOptions(
                    true, false, true, true, true, false, "none", "voice", null, true, false, true, false, 128_000, false)),
            MumboJsonContext.Default.NativeConnectPayload);
        Assert.Equal(
            """{"url":"ws://localhost","token":"t","channel_id":"c","room_name":"r","identity":"i","display_name":null,"options":{"muted":true,"deafened":false,"echo_cancellation":true,"noise_suppression":true,"auto_gain_control":true,"e2ee_enabled":false,"e2ee_mode":"none","audio_profile":"voice","audio_preset":null,"allow_screen_share":true,"allow_video":false,"auto_reconnect":true,"force_relay":false,"target_bitrate_bps":128000,"hi_res_audio":false}}""",
            connect);

        string loopback = JsonSerializer.Serialize(
            new NativeLoopbackPayload("s", "r", "u", "pt", "st", "pi", "si", "voice"),
            MumboJsonContext.Default.NativeLoopbackPayload);
        Assert.Equal(
            """{"session_id":"s","room_name":"r","url":"u","publisher_token":"pt","subscriber_token":"st","publisher_identity":"pi","subscriber_identity":"si","audio_profile":"voice"}""",
            loopback);
    }

    private static bool HasJsonNames(Type type) =>
        type.Namespace == "Mumbo.Core.Models"
        && (type.IsDefined(typeof(JsonConverterAttribute))
            || type.GetProperties().Any(p => p.IsDefined(typeof(JsonPropertyNameAttribute))));
}
