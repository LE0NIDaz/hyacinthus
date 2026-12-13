package io.github.rainstudent;

import android.content.Context;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

/** Small Material 3 style helpers with Android 12+ dynamic color. */
final class Ui {
    final int primary;
    final int onPrimary;
    final int primaryContainer;
    final int onPrimaryContainer;
    final int surface;
    final int surfaceVariant;
    final int onSurface;
    final int onSurfaceVariant;
    final int outline;
    final int background;
    final boolean dark;

    private Ui(int primary, int onPrimary, int primaryContainer, int onPrimaryContainer,
               int surface, int surfaceVariant, int onSurface, int onSurfaceVariant,
               int outline, int background, boolean dark) {
        this.primary = primary;
        this.onPrimary = onPrimary;
        this.primaryContainer = primaryContainer;
        this.onPrimaryContainer = onPrimaryContainer;
        this.surface = surface;
        this.surfaceVariant = surfaceVariant;
        this.onSurface = onSurface;
        this.onSurfaceVariant = onSurfaceVariant;
        this.outline = outline;
        this.background = background;
        this.dark = dark;
    }

    static Ui of(Context context) {
        boolean dark = (context.getResources().getConfiguration().uiMode
                & android.content.res.Configuration.UI_MODE_NIGHT_MASK)
                == android.content.res.Configuration.UI_MODE_NIGHT_YES;
        try {
            if (Build.VERSION.SDK_INT >= 31) {
                if (dark) {
                    return new Ui(context.getColor(android.R.color.system_accent1_200),
                            context.getColor(android.R.color.system_accent1_900),
                            context.getColor(android.R.color.system_accent1_700),
                            context.getColor(android.R.color.system_accent1_100),
                            context.getColor(android.R.color.system_neutral1_800),
                            context.getColor(android.R.color.system_neutral1_700),
                            context.getColor(android.R.color.system_neutral1_10),
                            context.getColor(android.R.color.system_neutral1_200),
                            context.getColor(android.R.color.system_neutral1_500),
                            context.getColor(android.R.color.system_neutral1_900), true);
                }
                return new Ui(context.getColor(android.R.color.system_accent1_500),
                        context.getColor(android.R.color.system_accent1_10),
                        context.getColor(android.R.color.system_accent1_100),
                        context.getColor(android.R.color.system_accent1_900),
                        context.getColor(android.R.color.system_neutral1_10),
                        context.getColor(android.R.color.system_neutral1_100),
                        context.getColor(android.R.color.system_neutral1_900),
                        context.getColor(android.R.color.system_neutral1_600),
                        context.getColor(android.R.color.system_neutral1_500),
                        context.getColor(android.R.color.system_neutral1_50), false);
            }
        } catch (RuntimeException ignored) {
            // Fall through to the fixed palette.
        }
        if (dark) {
            return new Ui(0xffb3c6f9, 0xff1a2b52, 0xff334671, 0xffd9e2ff,
                    0xff2f3035, 0xff46464b, 0xfffefbff, 0xffc7c6cb,
                    0xff76777c, 0xff1a1b20, true);
        }
        return new Ui(0xff6476a5, 0xffffffff, 0xffd9e2ff, 0xff1a2b52,
                0xfffefbff, 0xffe3e2e7, 0xff1a1b20, 0xff5e5e63,
                0xff76777c, 0xfff1f0f6, false);
    }

    /** Material 3 Expressive：动态取色 + 大圆角 + 主题化对话框。 */
    static void applyTheme(android.app.Activity activity) {
        activity.setTheme(R.style.Theme_Hyacinthus);
    }

    GradientDrawable rounded(int color, int radiusDp, Context context) {
        GradientDrawable drawable = new GradientDrawable();
        drawable.setColor(color);
        drawable.setCornerRadius(dp(context, radiusDp));
        return drawable;
    }

    GradientDrawable outlined(int color, int strokeColor, int radiusDp, Context context) {
        GradientDrawable drawable = rounded(color, radiusDp, context);
        drawable.setStroke(dp(context, 1), strokeColor);
        return drawable;
    }

    Button filled(Context context, String text, Runnable action) {
        Button button = base(context, text, onPrimary);
        button.setBackground(rounded(primary, 24, context));
        button.setOnClickListener(view -> action.run());
        return button;
    }

    Button tonal(Context context, String text, Runnable action) {
        Button button = base(context, text, onPrimaryContainer);
        button.setBackground(rounded(primaryContainer, 24, context));
        button.setOnClickListener(view -> action.run());
        return button;
    }

    Button text(Context context, String text, Runnable action) {
        Button button = base(context, text, primary);
        button.setBackgroundColor(0x00000000);
        button.setOnClickListener(view -> action.run());
        return button;
    }

    private Button base(Context context, String text, int color) {
        Button button = new Button(context, null, android.R.attr.borderlessButtonStyle);
        button.setAllCaps(false);
        button.setText(text);
        button.setTextSize(14);
        button.setTextColor(color);
        button.setMinHeight(0);
        button.setMinimumHeight(0);
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setPadding(dp(context, 16), dp(context, 8), dp(context, 16), dp(context, 8));
        return button;
    }

    TextView title(Context context, String text, int sizeSp) {
        TextView view = new TextView(context);
        view.setText(text);
        view.setTextSize(sizeSp);
        view.setTextColor(onSurface);
        view.setTypeface(android.graphics.Typeface.create("sans-serif-medium",
                android.graphics.Typeface.NORMAL));
        return view;
    }

    TextView body(Context context, String text, int color, int sizeSp) {
        TextView view = new TextView(context);
        view.setText(text);
        view.setTextSize(sizeSp);
        view.setTextColor(color);
        view.setLineSpacing(dp(context, 2), 1f);
        return view;
    }

    static int dp(Context context, float value) {
        return Math.round(value * context.getResources().getDisplayMetrics().density);
    }

    static LinearLayout.LayoutParams lp(int width, int height) {
        return new LinearLayout.LayoutParams(width, height);
    }

    static View spacer(Context context, int heightDp) {
        View view = new View(context);
        view.setLayoutParams(new LinearLayout.LayoutParams(1, dp(context, heightDp)));
        return view;
    }
}
