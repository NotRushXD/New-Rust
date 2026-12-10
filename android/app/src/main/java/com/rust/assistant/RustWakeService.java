package com.rust.assistant;

import android.Manifest;
import android.app.ActivityOptions;
import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.speech.RecognitionListener;
import android.speech.RecognizerIntent;
import android.speech.SpeechRecognizer;
import androidx.core.app.NotificationCompat;
import androidx.core.content.ContextCompat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;

/**
 * Dynamic Wake Word Service: supports "Hey Rust", "Hey Kite", "Hey Rio"
 * with phonetic + Levenshtein fuzzy matching (handles misheard words like
 * "rus, rusht, rush, rast", "reo, riyo, lio", "kait, kit", "liiity, liy, litty"),
 * 20s recognizer watchdog, inline command capture, and Vivo/OEM heads-up fallback.
 */
public class RustWakeService extends Service {
    public static final String ACTION_STOP = "com.rust.assistant.WAKE_STOP";
    public static final String EXTRA_WAKE = "rust_wake";
    public static final String EXTRA_WAKE_COMMAND = "rust_wake_command";
    public static final String PREFS = "rust_wake_prefs_v1";
    public static final String KEY_ENABLED = "wake_enabled";
    public static final String KEY_LANG = "wake_lang";
    public static final String KEY_PERSONA = "wake_persona";

    private static final int FOREGROUND_ID = 90422;
    private static final int WAKE_NOTIF_ID = 90423;
    private static final long WAKE_COOLDOWN_MS = 3200L;
    private static final long WATCHDOG_MS = 20000L;

    private static final List<String> GREETINGS = Arrays.asList(
        "hey", "hay", "hi", "hello", "ok", "okay", "yo", "he", "a", "oye", "are", "sun"
    );
    private static final List<String> RUST_ALIASES = Arrays.asList(
        "rust", "rus", "rusht", "rush", "rast", "russ", "rusty", "roost", "rest", "rasta", "roast", "trust", "ras"
    );
    private static final List<String> RIO_ALIASES = Arrays.asList(
        "rio", "reo", "riyo", "lio", "leo", "ryo", "ria", "reyo", "rioo"
    );
    private static final List<String> KITE_ALIASES = Arrays.asList(
        "kite", "kait", "kit", "kyte", "kate", "kiet", "kight", "kaite"
    );
    private static final List<String> MISHEARD_CATCHALL = Arrays.asList(
        "liiity", "liy", "litty", "lity", "leety"
    );

    private static volatile boolean running = false;
    private static volatile boolean appForeground = false;
    private static volatile RustWakeService instance = null;

    private final Handler main = new Handler(Looper.getMainLooper());
    private SpeechRecognizer recognizer;
    private boolean listening = false;
    private boolean destroyed = false;
    private int errorStreak = 0;
    private long lastWakeAt = 0L;

    private final Runnable watchdogRunnable = () -> {
        if (destroyed || appForeground) return;
        if (listening) {
            releaseRecognizer();
            scheduleRestart(400L);
        }
    };

    public static boolean isRunning() { return running; }

    public static boolean isEnabled(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_ENABLED, false);
    }

    public static void setEnabled(Context ctx, boolean enabled) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_ENABLED, enabled).apply();
    }

    public static String getPersona(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_PERSONA, "Rust");
    }

    public static void setPersona(Context ctx, String persona) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(KEY_PERSONA, persona).apply();
        if (instance != null && running) {
            instance.updateForegroundNotification();
        }
    }

    public static String getLang(Context ctx) {
        return ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_LANG, "en-IN");
    }

    public static void setLang(Context ctx, String lang) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString(KEY_LANG, lang).apply();
    }

    public static void setAppForeground(boolean fg) {
        appForeground = fg;
        if (instance == null) return;
        if (fg) {
            instance.pauseListening();
        } else {
            instance.resumeListening();
        }
    }

    public static void startIfEnabled(Context ctx) {
        if (!isEnabled(ctx)) return;
        if (ContextCompat.checkSelfPermission(ctx, Manifest.permission.RECORD_AUDIO)
                != PackageManager.PERMISSION_GRANTED) return;
        try {
            Intent i = new Intent(ctx, RustWakeService.class);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ctx.startForegroundService(i);
            } else {
                ctx.startService(i);
            }
        } catch (Exception ignored) {}
    }

    public static void stopService(Context ctx) {
        setEnabled(ctx, false);
        try { ctx.stopService(new Intent(ctx, RustWakeService.class)); } catch (Exception ignored) {}
    }

    @Override
    public void onCreate() {
        super.onCreate();
        instance = this;
        running = true;
        destroyed = false;
        RustChannels.ensure(this);
        updateForegroundNotification();
        if (!appForeground) scheduleRestart(300L);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STOP.equals(intent.getAction())) {
            setEnabled(this, false);
            stopSelf();
            return START_NOT_STICKY;
        }
        updateForegroundNotification();
        if (!appForeground && !listening) scheduleRestart(300L);
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        destroyed = true;
        running = false;
        instance = null;
        main.removeCallbacksAndMessages(null);
        releaseRecognizer();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) { return null; }

    private void updateForegroundNotification() {
        String persona = getPersona(this);
        Intent stopI = new Intent(this, RustWakeService.class).setAction(ACTION_STOP);
        int flags = Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
            ? (PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE)
            : PendingIntent.FLAG_UPDATE_CURRENT;
        PendingIntent stopPi = PendingIntent.getService(this, 10, stopI, flags);

        Notification notif = new NotificationCompat.Builder(this, RustChannels.SERVICE)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Listening for \"Hey " + persona + "\"")
            .setContentText("Hands-free fuzzy wake word active")
            .setOngoing(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Turn Off", stopPi)
            .build();

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(FOREGROUND_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE);
            } else {
                startForeground(FOREGROUND_ID, notif);
            }
        } catch (Exception e) {
            try { startForeground(FOREGROUND_ID, notif); } catch (Exception ignored) {}
        }
    }

    private void pauseListening() {
        main.post(() -> {
            main.removeCallbacks(watchdogRunnable);
            releaseRecognizer();
        });
    }

    private void resumeListening() {
        if (!destroyed && isEnabled(this)) scheduleRestart(500L);
    }

    private void scheduleRestart(long delayMs) {
        main.removeCallbacksAndMessages(null);
        if (destroyed || appForeground || !isEnabled(this)) return;
        main.postDelayed(this::startListening, delayMs);
    }

    private void startListening() {
        if (destroyed || appForeground || !isEnabled(this)) return;
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO)
                != PackageManager.PERMISSION_GRANTED) return;
        try {
            releaseRecognizer();
            if (!SpeechRecognizer.isRecognitionAvailable(this)) return;
            recognizer = SpeechRecognizer.createSpeechRecognizer(this);
            recognizer.setRecognitionListener(new RecognitionListener() {
                @Override public void onReadyForSpeech(Bundle params) { errorStreak = 0; }
                @Override public void onBeginningOfSpeech() {}
                @Override public void onRmsChanged(float rmsdB) {}
                @Override public void onBufferReceived(byte[] buffer) {}
                @Override public void onEndOfSpeech() {}
                @Override public void onError(int error) {
                    listening = false;
                    main.removeCallbacks(watchdogRunnable);
                    errorStreak++;
                    long delay = Math.min(4000L, 450L * Math.max(1, errorStreak));
                    scheduleRestart(delay);
                }
                @Override public void onResults(Bundle results) {
                    listening = false;
                    main.removeCallbacks(watchdogRunnable);
                    handleMatches(results.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION));
                    scheduleRestart(350L);
                }
                @Override public void onPartialResults(Bundle partialResults) {
                    if (handleMatches(partialResults.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION))) {
                        releaseRecognizer();
                        scheduleRestart(1500L);
                    }
                }
                @Override public void onEvent(int eventType, Bundle params) {}
            });

            Intent intent = new Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH);
            intent.putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM);
            intent.putExtra(RecognizerIntent.EXTRA_LANGUAGE, getLang(this));
            intent.putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true);
            intent.putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 4);

            listening = true;
            recognizer.startListening(intent);
            main.postDelayed(watchdogRunnable, WATCHDOG_MS);
        } catch (Exception e) {
            listening = false;
            scheduleRestart(1500L);
        }
    }

    private void releaseRecognizer() {
        listening = false;
        try {
            if (recognizer != null) {
                recognizer.cancel();
                recognizer.destroy();
                recognizer = null;
            }
        } catch (Exception ignored) {}
    }

    private boolean handleMatches(ArrayList<String> matches) {
        if (matches == null || matches.isEmpty()) return false;
        long now = System.currentTimeMillis();
        if (now - lastWakeAt < WAKE_COOLDOWN_MS) return false;

        String activePersona = getPersona(this).toLowerCase(Locale.US);
        for (String raw : matches) {
            if (raw == null || raw.trim().isEmpty()) continue;
            String inlineCommand = matchWakeAndExtractCommand(raw.trim(), activePersona);
            if (inlineCommand != null) {
                lastWakeAt = now;
                triggerWakeLaunch(inlineCommand);
                return true;
            }
        }
        return false;
    }

    /**
     * Fuzzy phonetic + Levenshtein wake word matcher.
     * Returns "" if wake word alone matched, or the trailing inline command if spoken together.
     * Returns null if not a wake word match.
     */
    public static String matchWakeAndExtractCommand(String utterance, String activePersona) {
        String cleaned = utterance.toLowerCase(Locale.US).replaceAll("[^a-z0-9\\s]", " ").trim();
        if (cleaned.isEmpty()) return null;
        String[] words = cleaned.split("\\s+");

        List<String> targets = new ArrayList<>();
        if (activePersona.contains("rio")) targets.addAll(RIO_ALIASES);
        else if (activePersona.contains("kite")) targets.addAll(KITE_ALIASES);
        else targets.addAll(RUST_ALIASES);
        targets.addAll(MISHEARD_CATCHALL);

        // Check "<greeting> <persona_fuzzy> [optional command]"
        for (int i = 0; i < Math.min(words.length, 4); i++) {
            String w = words[i];
            boolean hasGreetingBefore = (i > 0 && GREETINGS.contains(words[i - 1]));
            double score = bestSimilarity(w, targets);

            if ((hasGreetingBefore && score >= 0.60) || (i == 0 && score >= 0.78)) {
                StringBuilder cmd = new StringBuilder();
                for (int j = i + 1; j < words.length; j++) {
                    if (cmd.length() > 0) cmd.append(' ');
                    cmd.append(words[j]);
                }
                return cmd.toString().trim();
            }
        }
        return null;
    }

    private static double bestSimilarity(String word, List<String> targets) {
        double best = 0.0;
        String pWord = phonetic(word);
        for (String t : targets) {
            if (word.equals(t)) return 1.0;
            double lev = 1.0 - ((double) levenshtein(word, t) / Math.max(word.length(), t.length()));
            double pLev = 1.0 - ((double) levenshtein(pWord, phonetic(t)) / Math.max(1, Math.max(pWord.length(), phonetic(t).length())));
            double score = Math.max(lev, pLev * 0.95);
            if (score > best) best = score;
        }
        return best;
    }

    private static String phonetic(String s) {
        return s.toLowerCase(Locale.US)
            .replaceAll("ph", "f")
            .replaceAll("sh", "s")
            .replaceAll("th", "t")
            .replaceAll("ck|q|c", "k")
            .replaceAll("w", "v")
            .replaceAll("z", "s")
            .replaceAll("[aeiouy]+", "a")
            .replaceAll("(.)\\1+", "$1");
    }

    private static int levenshtein(String a, String b) {
        int[][] dp = new int[a.length() + 1][b.length() + 1];
        for (int i = 0; i <= a.length(); i++) dp[i][0] = i;
        for (int j = 0; j <= b.length(); j++) dp[0][j] = j;
        for (int i = 1; i <= a.length(); i++) {
            for (int j = 1; j <= b.length(); j++) {
                int cost = a.charAt(i - 1) == b.charAt(j - 1) ? 0 : 1;
                dp[i][j] = Math.min(Math.min(dp[i - 1][j] + 1, dp[i][j - 1] + 1), dp[i - 1][j - 1] + cost);
            }
        }
        return dp[a.length()][b.length()];
    }

    private void triggerWakeLaunch(String inlineCommand) {
        PowerManager.WakeLock wl = null;
        try {
            PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
            if (pm != null) {
                wl = pm.newWakeLock(PowerManager.SCREEN_BRIGHT_WAKE_LOCK | PowerManager.ACQUIRE_CAUSES_WAKEUP, "rust:wake_screen");
                wl.acquire(4000L);
            }
        } catch (Exception ignored) {}

        Intent launch = new Intent(this, MainActivity.class);
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        launch.putExtra(EXTRA_WAKE, true);
        if (!inlineCommand.isEmpty()) launch.putExtra(EXTRA_WAKE_COMMAND, inlineCommand);

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                ActivityOptions opts = ActivityOptions.makeBasic();
                opts.setPendingIntentBackgroundActivityStartMode(ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED);
                startActivity(launch, opts.toBundle());
            } else {
                startActivity(launch);
            }
        } catch (Exception e) {
            // Vivo / OEM fallback: high-priority full-screen heads-up notification
            try {
                int flags = Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                    ? (PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE)
                    : PendingIntent.FLAG_UPDATE_CURRENT;
                PendingIntent pi = PendingIntent.getActivity(this, WAKE_NOTIF_ID, launch, flags);
                NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
                if (nm != null) {
                    Notification n = new NotificationCompat.Builder(this, RustChannels.ALARMS)
                        .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                        .setContentTitle(getPersona(this) + " is listening")
                        .setContentText(inlineCommand.isEmpty() ? "Tap to speak" : inlineCommand)
                        .setPriority(NotificationCompat.PRIORITY_MAX)
                        .setFullScreenIntent(pi, true)
                        .setContentIntent(pi)
                        .setAutoCancel(true)
                        .build();
                    nm.notify(WAKE_NOTIF_ID, n);
                }
            } catch (Exception ignored) {}
        } finally {
            if (wl != null && wl.isHeld()) {
                try { wl.release(); } catch (Exception ignored) {}
            }
        }
    }
}
