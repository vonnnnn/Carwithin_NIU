package com.example.carwithin

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CarLifeWidgetTest {
    @Test fun adaptsToCurrentBounds() {
        assertEquals(WidgetSize.SMALL, WidgetSize.forBounds(145, 150))
        assertEquals(WidgetSize.WIDE, WidgetSize.forBounds(330, 155))
        assertEquals(WidgetSize.LARGE, WidgetSize.forBounds(310, 325))
    }

    @Test fun readingExpiresAfterFifteenMinutes() {
        val reading = WidgetReading(NiuKqiBatteryInfo(0, 0), 100L)
        assertFalse(reading.fresh(99L))
        assertTrue(reading.fresh(900099L))
        assertFalse(reading.fresh(900100L))
    }

    @Test fun selectOnlyPublicNiuAssets() {
        val art = NiuWidgetArt.parse(JSONObject().put("index_scooter_img", "//img.niu.com/car.png")
            .put("list_scooter_img", "http://img.niucache.com/list.png")
            .put("index_scooter_img_dark", "https://cdn.niu.net/dark.png"))
        assertEquals(listOf("https://img.niu.com/car.png", "https://img.niucache.com/list.png"), art.day)
        assertEquals(listOf("https://cdn.niu.net/dark.png"), art.night)
        listOf("https://niu.com.example.org/a", "https://user@niu.com/a", "file:///a", "https://badniu.com/a", "")
            .forEach { assertTrue(NiuWidgetArt.parse(JSONObject().put("index_scooter_img", it)).day.isEmpty()) }
    }
}
