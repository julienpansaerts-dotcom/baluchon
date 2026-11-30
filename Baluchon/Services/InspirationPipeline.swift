import CoreLocation
import Foundation
import SwiftData

/// Import et analyse des inspirations : liens, textes, photos, contenus partagés.
@MainActor
enum InspirationPipeline {
    /// Importe ce que l'extension de partage a déposé.
    static func importSharedInbox(into context: ModelContext) async {
        for (item, imageData) in SharedInbox.pendingItems() {
            await add(urlString: item.urlString, text: item.text ?? "", imageData: imageData, into: context)
            SharedInbox.remove(item)
        }
    }

    static func add(urlString: String?, text: String, imageData: Data?, into context: ModelContext) async {
        let cleanURL = urlString?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let source: InspirationSource
        if let detected = InspirationSource.detect(urlString: cleanURL) {
            source = detected
        } else {
            source = imageData != nil ? .photo : .text
        }
        let inspiration = Inspiration(source: source, urlString: cleanURL, text: text, imageData: imageData)
        context.insert(inspiration)
        try? context.save()
        await analyze(inspiration, context: context)
    }

    /// Analyse un contenu. `forcedDestination` : destination choisie à la main (reclassement).
    static func analyze(_ inspiration: Inspiration, context: ModelContext, forcedDestination: Destination? = nil) async {
        var corpus: [String] = [inspiration.title, inspiration.text]
        var mapsHint: GoogleMapsLinkParser.Result?

        if let urlString = inspiration.urlString, let url = URL(string: urlString) {
            let metadata = await LinkMetadataFetcher.fetch(url)
            if let title = metadata.title { corpus.append(title) }
            if let description = metadata.description { corpus.append(description) }
            if inspiration.title.isEmpty {
                inspiration.title = metadata.title ?? url.host ?? urlString
            }
            if inspiration.imageData == nil, let imageURL = metadata.imageURL,
               let fetched = try? await URLSession.shared.data(from: imageURL) {
                inspiration.imageData = fetched.0
            }
            let finalURL = metadata.finalURL ?? url
            corpus.append(finalURL.path.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
                .removingPercentEncoding ?? "")
            if inspiration.source == .googleMaps {
                mapsHint = GoogleMapsLinkParser.parse(finalURL)
                if let name = mapsHint?.name { corpus.append(name) }
            }
        }

        if let data = inspiration.imageData {
            corpus.append(await TextRecognizer.recognizeText(in: data))
        }

        let fullText = corpus.filter { !$0.isEmpty }.joined(separator: "\n")
        var result: AnalysisResult
        if let forced = forcedDestination {
            result = KeywordAnalyzer.analyze(text: fullText + "\n" + forced.name, catalog: [forced], includeWorld: false)
            result.destinationKey = forced.key
        } else {
            result = KeywordAnalyzer.analyze(text: fullText)
        }

        // Lien Google Maps : on place le lieu grâce à ses coordonnées.
        if let hint = mapsHint, let lat = hint.latitude, let lon = hint.longitude,
           let nearest = KeywordAnalyzer.nearestDestination(latitude: lat, longitude: lon) {
            let (destination, city) = nearest
            if result.destinationKey == nil { result.destinationKey = destination.key }
            if result.destinationKey == destination.key, let name = hint.name {
                let category = KeywordAnalyzer.category(forContext: fullText) ?? .sight
                result.places.insert(DetectedPlace(name: name, category: category, city: city.name,
                                                   latitude: lat, longitude: lon, leadDays: 0), at: 0)
            }
        } else if let hint = mapsHint, let lat = hint.latitude, let lon = hint.longitude,
                  let hit = await PlaceGeocoder.search(hint.name ?? "\(lat),\(lon)",
                                                       near: CLLocationCoordinate2D(latitude: lat, longitude: lon)) {
            // Lieu hors catalogue : le pays vient de Plans.
            if result.destinationKey == nil { result.destinationKey = hit.destinationKey }
            if result.destinationKey == hit.destinationKey {
                result.places.insert(DetectedPlace(name: hint.name ?? hit.name, category: hit.category ?? .sight, city: hit.city,
                                                   latitude: lat, longitude: lon, leadDays: 0), at: 0)
            }
        }

        // IA embarquée (si disponible) : complète la destination et les lieux.
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), OnDeviceAI.isAvailable, !fullText.isEmpty,
           let generated = try? await OnDeviceAI.analyze(text: fullText) {
            merge(generated, into: &result)
        }
        #endif

        // Plans (MapKit) : pays des contenus hors catalogue, coordonnées et nouveaux lieux.
        await enrichWithMaps(&result, text: fullText)

        inspiration.destinationKey = result.destinationKey
        inspiration.isAnalyzed = true
        if inspiration.title.isEmpty {
            let firstLine = fullText.components(separatedBy: .newlines).first { !$0.isEmpty } ?? "Inspiration"
            inspiration.title = String(firstLine.prefix(80))
        }

        if let key = result.destinationKey {
            insertPlaces(result.places, destinationKey: key, inspirationID: inspiration.id, context: context)
        }
        try? context.save()
    }

    /// Classe (ou reclasse) un contenu dans une destination choisie à la main, puis relance l'analyse.
    static func assign(_ inspiration: Inspiration, to destination: Destination, context: ModelContext) async {
        removePendingPlaces(of: inspiration, context: context)
        inspiration.destinationKey = destination.key
        try? context.save()
        await analyze(inspiration, context: context, forcedDestination: destination)
    }

    /// Supprime un contenu et les idées encore à trier qui venaient de lui.
    static func delete(_ inspiration: Inspiration, context: ModelContext) {
        removePendingPlaces(of: inspiration, context: context)
        context.delete(inspiration)
        try? context.save()
    }

    /// Supprime un timbre entier : tous ses contenus et toutes ses idées.
    static func deleteDestination(_ key: String, context: ModelContext) {
        let optionalKey: String? = key
        let inspirations = (try? context.fetch(FetchDescriptor<Inspiration>(predicate: #Predicate { $0.destinationKey == optionalKey }))) ?? []
        let places = (try? context.fetch(FetchDescriptor<PlaceItem>(predicate: #Predicate { $0.destinationKey == key }))) ?? []
        inspirations.forEach { context.delete($0) }
        places.forEach { context.delete($0) }
        try? context.save()
    }

    /// Relance la détection sur les contenus restés sans destination.
    static func retryUnclassified(context: ModelContext) async {
        let descriptor = FetchDescriptor<Inspiration>(predicate: #Predicate { $0.isAnalyzed == true && $0.destinationKey == nil })
        for inspiration in (try? context.fetch(descriptor)) ?? [] {
            await analyze(inspiration, context: context)
        }
    }

    private static func removePendingPlaces(of inspiration: Inspiration, context: ModelContext) {
        let id: UUID? = inspiration.id
        let descriptor = FetchDescriptor<PlaceItem>(predicate: #Predicate { $0.inspirationID == id })
        for place in (try? context.fetch(descriptor)) ?? [] where place.decision == .pending {
            context.delete(place)
        }
    }

    /// Cherche sur Plans les noms candidats (📍, entités, hashtags, lieux sans coordonnées).
    private static func enrichWithMaps(_ result: inout AnalysisResult, text: String) async {
        var queries = KeywordAnalyzer.candidateNames(in: text)
        for place in result.places where place.latitude == nil && !queries.contains(place.name) {
            queries.append(place.name)
        }
        queries = Array(queries.prefix(7))
        guard !queries.isEmpty else { return }

        let destination = DestinationCatalog.destination(for: result.destinationKey)
        let center = destination?.cities.first.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        let hits = await PlaceGeocoder.search(queries, near: center)
        guard !hits.isEmpty else { return }

        // Destination inconnue : vote des résultats (le pays le plus représenté l'emporte).
        if result.destinationKey == nil {
            let votes = Dictionary(grouping: hits, by: \.destinationKey)
            result.destinationKey = votes.max { $0.value.count < $1.value.count }?.key
        }
        guard let key = result.destinationKey else { return }
        let matching = hits.filter { $0.destinationKey == key || (key == "nyc" && $0.countryCode == "US") }

        // Coordonnées et ville des lieux déjà détectés.
        for index in result.places.indices where result.places[index].latitude == nil {
            let name = TextNormalizer.normalize(result.places[index].name)
            if let hit = matching.first(where: { TextNormalizer.normalize($0.query) == name || TextNormalizer.normalize($0.name) == name }) {
                result.places[index].latitude = hit.latitude
                result.places[index].longitude = hit.longitude
                if result.places[index].city == nil { result.places[index].city = hit.city }
            }
        }

        // Nouveaux lieux trouvés (restaurants, plages, musées…), pas les villes ni les pays.
        var known = Set(result.places.map { TextNormalizer.normalize($0.name) })
        for hit in matching where hit.category != nil {
            let name = TextNormalizer.normalize(hit.name)
            guard !known.contains(name), !known.contains(TextNormalizer.normalize(hit.query)) else { continue }
            known.insert(name)
            let category = KeywordAnalyzer.category(forContext: hit.query) ?? hit.category ?? .sight
            result.places.append(DetectedPlace(name: hit.name, category: category, city: hit.city,
                                               latitude: hit.latitude, longitude: hit.longitude, leadDays: 0))
        }
    }

    static func insertPlaces(_ places: [DetectedPlace], destinationKey: String, inspirationID: UUID?, context: ModelContext) {
        let key = destinationKey
        let descriptor = FetchDescriptor<PlaceItem>(predicate: #Predicate { $0.destinationKey == key })
        let existing = (try? context.fetch(descriptor)) ?? []
        var knownNames = Set(existing.map { TextNormalizer.normalize($0.name) })
        for place in places {
            let normalized = TextNormalizer.normalize(place.name)
            guard !knownNames.contains(normalized) else { continue }
            knownNames.insert(normalized)
            context.insert(PlaceItem(name: place.name, category: place.category, city: place.city, destinationKey: key,
                                     latitude: place.latitude, longitude: place.longitude,
                                     needsBooking: place.needsBooking, bookingLeadDays: place.leadDays,
                                     inspirationID: inspirationID))
        }
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    private static func merge(_ generated: GeneratedInspiration, into result: inout AnalysisResult) {
        if result.destinationKey == nil, !generated.destination.isEmpty {
            let hints = ([generated.destination] + generated.places.map(\.city)).joined(separator: " ")
            result.destinationKey = KeywordAnalyzer.destination(named: hints)?.key
        }
        guard let destination = DestinationCatalog.destination(for: result.destinationKey) else { return }
        let known = Set(result.places.map { TextNormalizer.normalize($0.name) })
        for place in generated.places.prefix(10) where !place.name.isEmpty {
            if let catalogPlace = KeywordAnalyzer.catalogPlace(named: place.name, in: destination) {
                guard !known.contains(TextNormalizer.normalize(catalogPlace.name)) else { continue }
                result.places.append(DetectedPlace(name: catalogPlace.name, category: catalogPlace.category, city: catalogPlace.city,
                                                   latitude: catalogPlace.latitude, longitude: catalogPlace.longitude,
                                                   leadDays: catalogPlace.leadDays))
            } else if !known.contains(TextNormalizer.normalize(place.name)) {
                let city = KeywordAnalyzer.city(in: TextNormalizer.normalize(place.city), destination: destination)
                result.places.append(DetectedPlace(name: place.name, category: PlaceCategory(rawValue: place.category) ?? .sight,
                                                   city: city?.name ?? place.city.nilIfEmpty,
                                                   latitude: nil, longitude: nil, leadDays: 0))
            }
        }
    }
    #endif
}
