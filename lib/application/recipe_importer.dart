import 'ports/http_client.dart';
import 'ports/repositories.dart';
import 'ports/thumbnailer.dart';
import '../domain/ingredient_parser.dart';
import '../domain/recipe.dart';
import '../domain/recipe_extractor.dart';

sealed class ImportResult {
  const ImportResult();
}

/// An unsaved recipe to review in the editor (IMP-8).
class ImportDraft extends ImportResult {
  const ImportDraft(this.recipe, {required this.structured});

  final Recipe recipe;

  /// False when the page had no Recipe JSON-LD (IMP-5).
  final bool structured;
}

/// A recipe with this source URL already exists (IMP-9).
class ImportDuplicate extends ImportResult {
  const ImportDuplicate(this.existing, this.url);

  final Recipe existing;
  final Uri url;
}

/// The page could not be fetched (IMP-6), or the JSON-LD text is not valid
/// (IMP-12, without [url]). [url] is kept for retry.
class ImportFailure extends ImportResult {
  const ImportFailure(this.input, this.message, {this.url});

  final String input;
  final String message;
  final Uri? url;
}

/// Finds the first http(s) URL in shared or pasted text.
Uri? extractUrl(String text) {
  final m = RegExp(r'https?://[^\s<>"]+').firstMatch(text);
  if (m == null) return null;
  final raw = m.group(0)!.replaceFirst(RegExp(r'[.,;:!?)\]]+$'), '');
  final uri = Uri.tryParse(raw);
  return uri == null || uri.host.isEmpty ? null : uri;
}

class RecipeImporter {
  RecipeImporter({
    required this.http,
    required this.recipes,
    required this.thumbnailer,
    this.extractor = const RecipeExtractor(),
    this.parser = const IngredientParser(),
  });

  final HttpClient http;
  final RecipeRepository recipes;
  final Thumbnailer thumbnailer;
  final RecipeExtractor extractor;
  final IngredientParser parser;

  static const defaultServings = 4.0;

  /// Whether [text] holds a URL or JSON-LD that [import] can try.
  static bool canImport(String text) =>
      RecipeExtractor.findJson(text) != null || extractUrl(text) != null;

  /// Imports from a URL, or directly from JSON-LD text (IMP-11).
  Future<ImportResult> import(
    String input, {
    bool allowDuplicate = false,
  }) async {
    // Before looking for URLs: JSON-LD is full of them.
    final json = RecipeExtractor.findJson(input);
    if (json != null) {
      return _importJson(input, json, allowDuplicate: allowDuplicate);
    }

    final url = extractUrl(input);
    if (url == null) {
      return ImportFailure(input, 'Nessun indirizzo web o JSON-LD valido');
    }
    final urlText = url.toString();

    if (!allowDuplicate) {
      final existing = await recipes.findBySourceUrl(urlText);
      if (existing != null) return ImportDuplicate(existing, url);
    }

    final HttpResponse page;
    try {
      page = await http.get(url);
    } on Exception catch (e) {
      return ImportFailure(
        input,
        'Impossibile scaricare la pagina ($e)',
        url: url,
      );
    }
    if (!page.isOk) {
      return ImportFailure(
        input,
        'Impossibile scaricare la pagina (HTTP ${page.statusCode})',
        url: url,
      );
    }

    final html = page.body;
    final extracted = extractor.extract(html);
    if (extracted == null) {
      return ImportDraft(
        Recipe(
          title: extractor.pageTitle(html) ?? url.host,
          servings: defaultServings,
          sourceUrl: urlText,
        ),
        structured: false,
      );
    }

    return _draft(extracted, url);
  }

  Future<ImportResult> _importJson(
    String input,
    String json, {
    required bool allowDuplicate,
  }) async {
    // Pasted HTML may hold several scripts: look for the Recipe in all.
    final extracted = extractor.extractJson(json) ?? extractor.extract(input);
    if (extracted == null) {
      return ImportFailure(
        input,
        'Il JSON-LD non contiene una ricetta schema.org valida',
      );
    }
    final url = extractUrl(extracted.url ?? '');
    if (url != null && !allowDuplicate) {
      final existing = await recipes.findBySourceUrl(url.toString());
      if (existing != null) return ImportDuplicate(existing, url);
    }
    return _draft(extracted, url);
  }

  Future<ImportDraft> _draft(ExtractedRecipe extracted, Uri? url) async {
    return ImportDraft(
      Recipe(
        title: extracted.title,
        servings: extracted.servings ?? defaultServings,
        sourceUrl: url?.toString(),
        steps: extracted.steps,
        tags: extracted.tags, // IMP-10
        thumbnail: await _thumbnail(url, extracted.imageUrl),
        ingredients: [
          for (final line in extracted.ingredients)
            () {
              final p = parser.parse(line); // IMP-4
              return IngredientLine(
                original: line,
                quantity: p.quantity,
                unit: p.unit,
                name: p.name,
              );
            }(),
        ],
      ),
      structured: true,
    );
  }

  Future<List<int>?> _thumbnail(Uri? page, String? imageUrl) async {
    if (imageUrl == null) return null;
    try {
      final image = page?.resolve(imageUrl) ?? Uri.parse(imageUrl);
      if (!image.hasAuthority) return null; // Relative, without a page.
      final r = await http.get(image);
      if (!r.isOk) return null;
      return await thumbnailer.makeThumbnail(r.bodyBytes);
    } on Object {
      return null; // The image is optional.
    }
  }
}
