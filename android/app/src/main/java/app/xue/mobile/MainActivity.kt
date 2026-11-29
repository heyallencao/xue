package app.xue.mobile

import android.app.Activity
import android.os.Bundle
import android.view.Gravity
import android.widget.LinearLayout
import android.widget.TextView

/**
 * Stage B skeleton entry. It only reports the real build/runtime state:
 * observation, input, and app control are NOT implemented on Android yet, and
 * no capability may pretend otherwise.
 */
class MainActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(48, 48, 48, 48)
        }
        root.addView(TextView(this).apply {
            text = "雪糕 阶段 B 骨架"
            textSize = 22f
        })
        root.addView(TextView(this).apply {
            text = "设备观察、输入与 App 控制尚未实现；本入口只用于工程与行为样例验证。"
            textSize = 15f
            setPadding(0, 24, 0, 0)
        })
        setContentView(root)
    }
}
