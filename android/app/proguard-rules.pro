# ONNX Runtime is accessed via JNI; stripping it breaks flutter_onnxruntime.
-keep class ai.onnxruntime.** { *; }

# OpenList core (gomobile): the Go bridge is only reached through JNI, so R8 has
# no Dart-side reference to it and would otherwise strip the entry points.
-keep class openlistcore.** { *; }
-keep class go.** { *; }
