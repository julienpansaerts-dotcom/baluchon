import Foundation
import MapKit

/// Recherche de lieux via Plans (MapKit) : pays, ville, coordonnées et type de lieu.
/// Gratuit, sans clé d'API ; nécessite une connexion (sinon on s'en passe).
enum PlaceGeocoder {
    struct Hit: Equatable {
        let query: String
        let name: String
        let countryCode: String
        let city: String?
        let latitude: Double
        let longitude: Double
        /// Catégorie Baluchon déduite du type de lieu Apple (`nil` pour une ville, une région, une adresse).
        let category: PlaceCategory?

        var destinationKey: String {
            DestinationCatalog.key(forCountryCode: countryCode, latitude: latitude, longitude: longitude)
        }
    }

    static func search(_ query: String, near center: CLLocationCoordinate2D? = nil) async -> Hit? {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let center {
            request.region = MKCoordinateRegion(center: center, span: MKCoordinateSpan(latitudeDelta: 12, longitudeDelta: 12))
        }
        guard let response = try? await MKLocalSearch(request: request).start(),
              let item = response.mapItems.first else { return nil }
        let placemark = item.placemark
        guard let countryCode = placemark.isoCountryCode else { return nil }
        return Hit(query: query,
                   name: item.name ?? query,
                   countryCode: countryCode,
                   city: placemark.locality ?? placemark.subAdministrativeArea ?? placemark.administrativeArea,
                   latitude: placemark.coordinate.latitude,
                   longitude: placemark.coordinate.longitude,
                   category: category(for: item.pointOfInterestCategory))
    }

    /// Cherche plusieurs noms (en séquence, pour rester sous les limites de Plans).
    static func search(_ queries: [String], near center: CLLocationCoordinate2D? = nil) async -> [Hit] {
        var hits: [Hit] = []
        for query in queries {
            if let hit = await search(query, near: center) { hits.append(hit) }
        }
        return hits
    }

    static func category(for poi: MKPointOfInterestCategory?) -> PlaceCategory? {
        guard let poi else { return nil }
        switch poi {
        case .restaurant, .cafe, .bakery, .brewery, .winery, .foodMarket:
            return .restaurant
        case .hotel:
            return .hotel
        case .nightlife:
            return .nightlife
        case .store:
            return .shopping
        case .beach, .nationalPark, .park, .campground, .marina:
            return .nature
        case .museum, .library, .university, .theater:
            return .sight
        case .amusementPark, .aquarium, .zoo, .stadium, .movieTheater, .fitnessCenter:
            return .activity
        default:
            return .sight
        }
    }
}
