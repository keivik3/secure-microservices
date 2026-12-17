import time

import grpc


class MetricsInterceptor(grpc.ServerInterceptor):
    def __init__(self, requests, duration):
        self._requests = requests
        self._duration = duration

    def intercept_service(self, continuation, details):
        handler = continuation(details)
        if handler is None or handler.unary_unary is None:
            return handler
        method = details.method.rsplit("/", 1)[-1]

        def call(request, context):
            started = time.perf_counter()
            status = grpc.StatusCode.OK
            try:
                return handler.unary_unary(request, context)
            except grpc.RpcError as error:
                status = error.code()
                raise
            except Exception:
                status = grpc.StatusCode.INTERNAL
                raise
            finally:
                status = context.code() or status
                self._requests.labels(method, status.name).inc()
                self._duration.labels(method).observe(time.perf_counter() - started)

        return grpc.unary_unary_rpc_method_handler(
            call,
            request_deserializer=handler.request_deserializer,
            response_serializer=handler.response_serializer,
        )
