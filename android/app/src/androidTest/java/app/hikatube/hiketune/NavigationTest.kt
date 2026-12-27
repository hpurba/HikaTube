package app.hikatube.hiketune

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTextInput
import org.junit.Rule
import org.junit.Test

class NavigationTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    @Test fun unconfiguredAppHasOfflineLibraryAndRejectsInsecureSetup() {
        compose.onNodeWithText("HikaTube").assertIsDisplayed()
        compose.onNodeWithText("Library").performClick()
        compose.onNodeWithText("Downloads").performClick()
        compose.onNodeWithText("Offline library").assertIsDisplayed()
        compose.onNodeWithText("No completed offline copies.").assertIsDisplayed()
        compose.onNodeWithText("Connection").performClick()
        compose.onNodeWithText("API token").performTextInput("test-token")
        compose.onNodeWithText("Save and test").assertIsNotEnabled()
        compose.onNodeWithText("Backend HTTPS URL").performTextReplacement("http://example.com")
        compose.onNodeWithText("Save and test").performClick()
        compose.onNodeWithText("Use an HTTPS origin with no login, path, query or fragment.").assertIsDisplayed()
    }
}
