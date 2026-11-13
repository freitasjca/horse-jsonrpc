# horse-jsonrpc

JSON-RPC 2.0 server for the [Horse](https://github.com/HashLoad/horse) web framework.

- Implements the [JSON-RPC 2.0 specification](https://www.jsonrpc.org/specification): positional and named parameters, notifications, batches, the five standard error codes and the application error range.
- Transport-agnostic inside Horse: it reads the request body and writes the response, so it runs unchanged on every Horse provider (Indy, fphttpserver, HTTP.sys, epoll, IOCP, CrossSocket, mORMot, ICS, nghttp2). No provider defines.
- Optional WebSocket binding on the providers that can upgrade a connection.
- Optional registration of a whole interface: parameters are mapped from JSON by position or by name.
- Compiles with Delphi (10.4 Sydney or later recommended, XE7 minimum) and with Free Pascal.

## Install

```
boss install github.com/freitasjca/horse-jsonrpc
```

Or add `src/` to your unit search path. The only dependency is Horse (3.1.0 or later).

## Quick start

```pascal
uses
  Horse, Horse.JsonRpc, Horse.JsonRpc.Json;

function Subtract(const ACall: THorseJsonRpcCall): TJsonNode;
var
  LParams: TJsonArrayNode;
begin
  LParams := ACall.ParamsAsArray;
  Result := JsonNewInt64(JsonAsInt64(JsonArrayItem(LParams, 0)) -
                         JsonAsInt64(JsonArrayItem(LParams, 1)));
end;

begin
  THorseJsonRpcServer.Default.RegisterMethod('subtract', Subtract);
  THorse.Post('/rpc', THorseJsonRpc.New());
  THorse.Listen(9000);
end.
```

```
curl -s -X POST localhost:9000/rpc -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"subtract","params":[42,23],"id":1}'
{"jsonrpc":"2.0","result":19,"id":1}
```

The example above uses the process-wide default server, which works on every compiler. On Delphi you can also run any number of independent servers, each mounted on its own route:

```pascal
LBilling := THorseJsonRpcServer.Create;
LBilling.RegisterMethod('invoice.create', CreateInvoice);
THorse.Post('/billing/rpc', THorseJsonRpc.New(LBilling));
```

## Writing a handler

A handler receives one `THorseJsonRpcCall` and returns the JSON node that becomes `result`. Return `nil` for a `null` result. Every node you read from the call belongs to the request; every node you return belongs to the dispatcher. Never free either.

| Member | Meaning |
|---|---|
| `ACall.Method` | the method name as the client sent it |
| `ACall.Params` | the `params` node, or `nil` when absent |
| `ACall.ParamsAsArray` / `ParamsAsObject` | typed access, `nil` when the shape does not match |
| `ACall.Id` | the request id, `nil` for a notification |
| `ACall.IsNotification` | true when no answer will be sent |

To answer with a specific error, raise `EHorseJsonRpcError`:

```pascal
raise EHorseJsonRpcError.Create(-32001, 'Account not found', JsonNewString(AAccountId));
```

The code is yours to choose; the specification reserves -32000 to -32099 for application errors. Any other exception becomes `Internal error` (-32603) with no detail, unless you turn `ExposeInternalErrorMessages` on.

Handlers run on the provider's I/O or worker threads. Make them thread-safe.

## Registering an interface

```pascal
uses
  Horse.JsonRpc.Rtti;

type
  ICalculator = interface(IInvokable)
    ['{3B0C7B1E-5A5E-4C4C-9B0D-6F1F0E2D7A11}']
    function Add(const A, B: Integer): Integer;
    function Greet(const AName: string): string;
  end;

  TCalculator = class(TInterfacedObject, ICalculator)
  public
    function Add(const A, B: Integer): Integer;
    function Greet(const AName: string): string;
  end;

THorseJsonRpcRtti.RegisterService<ICalculator>(LServer, TCalculator.Create, 'calc.');
```

This registers `calc.Add` and `calc.Greet`. Clients may pass parameters by position (`[2, 3]`) or by name (`{"a": 2, "b": 3}`, names matched without regard to case). A count or type mismatch is answered with `Invalid params` (-32602).

Supported parameter and return types:

| Pascal type | JSON |
|---|---|
| Integer family (`Integer`, `Int64`, `Byte`, ...) | number without a fraction |
| `Double`, `Single`, `Extended`, `Currency` | number |
| `Boolean` | `true` / `false` |
| `string` | string |
| `TJsonNode` or a descendant (`TJSONObject`, `TJSONArray`) | that node; the handler receives it without owning it, and a returned node is taken over |
| procedure (no return value) | `result: null` |

Anything else, including `var` and `out` parameters, is refused when you register, with the method and parameter named in the message.

Two rules for the implementing class:

- Keep reference counting as it is. The server holds an interface reference for its whole life, which keeps the instance alive. Do not override `_AddRef`/`_Release` to return -1: on Free Pascal trunk, an interface whose class does that access-violates when it enters a generic method, and registration is one.
- On Free Pascal, the unit that declares the interface needs `{$M+}` and `{$RTTI EXPLICIT METHODS([vcPublic])}` inside its interface section, or the interface exposes no methods and registration refuses it.

Free Pascal also needs the `libffi` package on the unit path and the libffi library at run time, because its runtime has no built-in function-call manager. Define `JSONRPC_NO_FFI` to drop that import if you provide another manager. Delphi needs nothing extra.

## Over WebSocket

```pascal
uses
  Horse.JsonRpc.WebSocket;

THorse.Get('/rpc-ws',
  procedure(Req: THorseRequest; Res: THorseResponse)
  begin
    Res.UpgradeToWebSocket(
      procedure(const AConn: IHorseWebSocketConnection)
      begin
        THorseJsonRpcWebSocket.Attach(AConn, LServer);
      end);
  end);
```

Every text frame is one request or batch; every answer is one text frame; notifications produce none. Works on the providers that register a WebSocket upgrader in Horse: Indy, epoll, IOCP, the Free Pascal daemon and LCL shapes, and nghttp2 (over HTTP/2). CrossSocket, mORMot and ICS have no WebSocket support, so the upgrade itself answers 501 there.

`Attach` takes over the connection's message and disconnect callbacks. If you need your own disconnect handler, pass `False` as the third argument and call `Detach` from it.

## Configuration

Pass a `THorseJsonRpcConfig` to the server's constructor. Start from `THorseJsonRpcConfig.Default` and change what you need.

| Field | Default | Effect |
|---|---|---|
| `MaxBodyLength` | 1 MB | longer bodies are answered with HTTP 413 before parsing (0 = unlimited) |
| `MaxBatchLength` | 32 | longer batches get one `Invalid Request` (0 = unlimited) |
| `AllowBatch` | true | when false, every batch gets one `Invalid Request` |
| `AllowNotifications` | true | when false, a notification gets an `Invalid Request` with a null id |
| `CaseSensitiveMethodNames` | false | by default names are matched without regard to case |
| `ExposeInternalErrorMessages` | false | when true, `error.data` carries the exception class and message |
| `RequireJsonContentType` | false | when true, a body whose Content-Type is not `application/json...` gets HTTP 415 |
| `NotificationHttpStatus` | 204 | status when there is nothing to answer; the Model Context Protocol expects 202 |
| `ContentType` | `application/json; charset=utf-8` | Content-Type of every JSON answer |

## HTTP mapping

Every JSON-RPC outcome, success or error, is HTTP 200 with a JSON body. A notification, or a batch made only of notifications, gets `NotificationHttpStatus` with an empty body. Only two refusals happen at the HTTP level, before any JSON is read: an oversized body (413) and, when enabled, a wrong Content-Type (415).

## Free Pascal notes

- A Horse route callback on Free Pascal is a plain procedure, so a server cannot be captured in a closure there. Use the default server, or write a three-line procedure that calls `MyServer.Handle(Req, Res)` and mount that with `THorse.Post`.
- Everything in this package compiles with plain procedures; the samples and tests avoid anonymous methods for that reason.

## Tests

`tests/HorseJsonRpcTests.dpr` drives the dispatcher in-process with the examples from section 7 of the specification plus envelope, configuration and interface-registration cases. It opens no socket, so it runs the same on both compilers and exits non-zero on any failure. `tests/build-fpc.sh` builds and runs it with Free Pascal. `tests/spec-examples.sh` repeats the specification examples over HTTP against `samples/HorseJsonRpcSample.dpr` with curl and jq, checking status codes and bodies.

## License

MIT, like Horse.
