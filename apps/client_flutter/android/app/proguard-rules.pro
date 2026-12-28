# WorkManager (androidx.work:work-runtime:2.10.0) ships a PREBUILT Room database.
# Room 2.6.1 instantiates `androidx.work.impl.WorkDatabase_Impl` and its generated
# auto-migrations by reflection (`Class.forName(...).getDeclaredConstructor()`).
# With R8 full mode enabled for release builds, nothing in app code references that
# no-arg constructor directly, so R8 keeps the class (Room's own rule is only
# `-keep class * extends androidx.room.RoomDatabase`) but strips `<init>()`, and
# WorkManagerInitializer then crashes the process at startup with:
#   java.lang.NoSuchMethodException: androidx.work.impl.WorkDatabase_Impl.<init> []
# Keep the generated database class graph explicitly.
-keep class androidx.work.impl.WorkDatabase* { *; }
-keep class androidx.work.impl.model.** { *; }
