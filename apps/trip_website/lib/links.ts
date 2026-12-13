export const externalLinks = {
  riderApp: process.env.NEXT_PUBLIC_RIDER_APP_STORE_URL || "/download#rider",
  driverApp: process.env.NEXT_PUBLIC_DRIVER_APP_STORE_URL || "/download#driver",
  tripMediaWeb: process.env.NEXT_PUBLIC_TRIP_MEDIA_WEB_URL || "/advertise",
  supportEmail: process.env.NEXT_PUBLIC_SUPPORT_EMAIL || "hello@trip.example",
}

export const heroImage = {
  src: "https://images.unsplash.com/photo-1746171013914-41f9fe4fbbca?crop=entropy&cs=srgb&fm=jpg&ixlib=rb-4.1.0&q=85",
  alt: "People crossing a busy city road with cars moving through the street",
  credit: "Photo by proudlyswazi on Unsplash",
  source: "https://unsplash.com/photos/people-crossing-a-busy-road-with-cars-driving-uMaxlNR6NyI",
}
