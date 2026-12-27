import io
import logging
import unittest
from pathlib import Path
from xml.etree import ElementTree

import numpy as np
from PIL import Image

import app as app_module
from app import app
from engine.contour import scale_contours
from engine.field import MAX_DIM, load_and_preprocess
from engine.march import PARAM_BOUNDS, suggest_params
from engine.compose import compose_canvas, parse_aspect
from engine.color import assign_layers, default_palette, DEFAULT_PALETTE
from engine.export import (contours_to_svg_string_fast, contours_to_svg_layered,
                           _pen_stroke_vb, UNITS_TO_MM)
from engine.smooth import rdp_polyline, decimate_contours


ROOT = Path(__file__).resolve().parent.parent
EXAMPLE = ROOT / 'examples' / 'contour_woman.webp'


def image_bytes(size=(32, 24), color=(128, 96, 64), fmt='PNG'):
    buf = io.BytesIO()
    Image.new('RGB', size, color).save(buf, format=fmt)
    buf.seek(0)
    return buf


def expected_processed_size(size, max_dim=MAX_DIM):  # track the live engine cap, not a frozen 640
    w, h = size
    if max(w, h) <= max_dim:
        return size
    if w >= h:
        return max_dim, int(h * max_dim / w)
    return int(w * max_dim / h), max_dim


class PreprocessTests(unittest.TestCase):
    def test_preprocess_returns_original_and_processed_dimensions_below_cap(self):
        rgb, original_size, processed_size = load_and_preprocess(
            image_bytes(size=(320, 200)),
            max_dim=640,
        )

        self.assertEqual(original_size, (320, 200))
        self.assertEqual(processed_size, (320, 200))
        self.assertEqual(rgb.shape, (200, 320, 3))

    def test_preprocess_returns_original_and_processed_dimensions_above_cap(self):
        rgb, original_size, processed_size = load_and_preprocess(
            image_bytes(size=(1000, 500)),
            max_dim=640,
        )

        self.assertEqual(original_size, (1000, 500))
        self.assertEqual(processed_size, (640, 320))
        self.assertEqual(rgb.shape, (320, 640, 3))


class GeometryTests(unittest.TestCase):
    def test_scale_contours_maps_processed_points_to_original_space(self):
        contours = [{
            'points': np.array([[0, 0], [320, 640]], dtype=np.float32),
            'threshold': 1.0,
            'normalized_t': 0.5,
        }]

        scaled = scale_contours(contours, from_size=(640, 320), to_size=(1000, 500))

        np.testing.assert_allclose(
            scaled[0]['points'],
            np.array([[0, 0], [500, 1000]], dtype=np.float32),
        )
        np.testing.assert_allclose(
            contours[0]['points'],
            np.array([[0, 0], [320, 640]], dtype=np.float32),
        )


class ProcessEndpointTests(unittest.TestCase):
    def setUp(self):
        self.client = app.test_client()

    def post_example(self, **fields):
        with EXAMPLE.open('rb') as f:
            data = {'image': (f, EXAMPLE.name)}
            data.update(fields)
            return self.client.post('/process', data=data, content_type='multipart/form-data')

    def post_tiny(self, **fields):
        data = {'image': (image_bytes(), 'tiny.png')}
        data.update(fields)
        return self.client.post('/process', data=data, content_type='multipart/form-data')

    def test_process_exports_svg_at_original_dimensions_and_reports_processing_grid(self):
        with Image.open(EXAMPLE) as img:
            original_size = img.size
        processed_size = expected_processed_size(original_size)

        response = self.post_example()

        self.assertEqual(response.status_code, 200, response.get_data(as_text=True))
        payload = response.get_json()
        root = ElementTree.fromstring(payload['svg'])

        self.assertEqual(payload['img_width'], original_size[0])
        self.assertEqual(payload['img_height'], original_size[1])
        self.assertEqual(payload['processing_width'], processed_size[0])
        self.assertEqual(payload['processing_height'], processed_size[1])
        self.assertEqual(root.attrib['width'], str(original_size[0]))
        self.assertEqual(root.attrib['height'], str(original_size[1]))
        self.assertEqual(root.attrib['viewBox'], f'0 0 {original_size[0]} {original_size[1]}')
        self.assertEqual(payload['stats']['grid'], f'{processed_size[0]}x{processed_size[1]}')
        self.assertEqual(
            payload['stats']['segments'],
            max(payload['stats']['total_points'] - payload['stats']['paths'], 0),
        )

    def test_malformed_numeric_form_values_return_400(self):
        bad_values = {
            'levels': 'not-an-int',
            'smooth': 'not-a-float',
            'lum_mix': 'nan',
            'wt_range': 'inf',
            'seed_x': '',
            'seed_y': '1.25',
        }

        for name, value in bad_values.items():
            with self.subTest(name=name):
                response = self.post_tiny(**{name: value})
                self.assertEqual(response.status_code, 400, response.get_data(as_text=True))
                self.assertIn(name, response.get_json()['error'])

    def test_missing_empty_and_corrupt_images_return_400(self):
        no_image = self.client.post('/process', data={}, content_type='multipart/form-data')
        self.assertEqual(no_image.status_code, 400)

        empty_image = self.client.post(
            '/process',
            data={'image': (io.BytesIO(b''), 'empty.png')},
            content_type='multipart/form-data',
        )
        self.assertEqual(empty_image.status_code, 400)
        self.assertIn('image', empty_image.get_json()['error'].lower())

        corrupt_image = self.client.post(
            '/process',
            data={'image': (io.BytesIO(b'not an image'), 'corrupt.png')},
            content_type='multipart/form-data',
        )
        self.assertEqual(corrupt_image.status_code, 400)
        self.assertIn('image', corrupt_image.get_json()['error'].lower())


class SuggestParamsTests(unittest.TestCase):
    def _assert_within_bounds(self, suggestion):
        for name, (lo, hi) in PARAM_BOUNDS.items():
            if name in suggestion:
                self.assertGreaterEqual(suggestion[name], lo)
                self.assertLessEqual(suggestion[name], hi)
        self.assertGreaterEqual(suggestion['levels'], 60)
        self.assertLessEqual(suggestion['levels'], 150)
        self.assertIsInstance(suggestion['levels'], int)

    def test_suggest_params_stays_within_bounds_for_extremes(self):
        for gray in (np.zeros((40, 40), dtype=np.float32),     # all black
                     np.ones((40, 40), dtype=np.float32),       # all white
                     np.full((40, 40), 0.5, dtype=np.float32)): # flat mid-grey
            with self.subTest(mean=float(gray.mean())):
                self._assert_within_bounds(suggest_params(gray))

    def test_suggest_params_on_real_sample_image(self):
        with EXAMPLE.open('rb') as f:
            rgb, _, _ = load_and_preprocess(f)
        gray = rgb.mean(axis=2).astype(np.float32) / 255.0
        self._assert_within_bounds(suggest_params(gray))

    def test_darker_image_gets_higher_floor(self):
        bright = np.full((40, 40), 0.9, dtype=np.float32)
        dark = np.full((40, 40), 0.05, dtype=np.float32)
        self.assertGreater(
            suggest_params(dark)['MARCH_FLOOR'],
            suggest_params(bright)['MARCH_FLOOR'],
        )


class AutotuneEndpointTests(unittest.TestCase):
    def setUp(self):
        self.client = app.test_client()

    def test_autotune_returns_levels_and_in_bounds_knobs(self):
        data = {'image': (image_bytes(size=(64, 48)), 'tiny.png')}
        response = self.client.post('/autotune', data=data,
                                    content_type='multipart/form-data')
        self.assertEqual(response.status_code, 200, response.get_data(as_text=True))
        payload = response.get_json()
        self.assertIn('levels', payload)
        self.assertIn('knobs', payload)
        self.assertGreaterEqual(payload['levels'], 60)
        self.assertLessEqual(payload['levels'], 150)
        for name, value in payload['knobs'].items():
            lo, hi = PARAM_BOUNDS[name]
            self.assertGreaterEqual(value, lo)
            self.assertLessEqual(value, hi)

    def test_autotune_missing_image_returns_400(self):
        response = self.client.post('/autotune', data={},
                                    content_type='multipart/form-data')
        self.assertEqual(response.status_code, 400)


def _contour(points, normalized_t=0.5, layer=None):
    c = {'points': np.asarray(points, dtype=np.float32),
         'threshold': 1.0, 'normalized_t': normalized_t}
    if layer is not None:
        c['layer'] = layer
    return c


class ParseAspectTests(unittest.TestCase):
    def test_blank_and_none_mean_source_aspect(self):
        self.assertIsNone(parse_aspect(None))
        self.assertIsNone(parse_aspect(''))
        self.assertIsNone(parse_aspect('   '))

    def test_ratio_forms(self):
        self.assertAlmostEqual(parse_aspect('2:1'), 2.0)
        self.assertAlmostEqual(parse_aspect('7:3.5'), 2.0)
        self.assertAlmostEqual(parse_aspect('84x42'), 2.0)
        self.assertAlmostEqual(parse_aspect('3,2'), 1.5)
        self.assertAlmostEqual(parse_aspect('1.85'), 1.85)

    def test_malformed_and_nonpositive_raise(self):
        for bad in ('abc', '0:1', '2:0', '-2:1', 'nan:1'):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    parse_aspect(bad)


class ComposeCanvasTests(unittest.TestCase):
    def setUp(self):
        # Portrait subject (W=60, H=100), distinct mid value so margins stand out.
        self.lum = np.full((100, 60), 120.0, dtype=np.float32)

    def test_contain_widens_to_aspect_and_centers_subject(self):
        canvas, (cw, ch), seed, rect = compose_canvas(self.lum, 2.0, fit='contain',
                                                       margin_fill='light')
        self.assertEqual((cw, ch), (200, 100))
        self.assertAlmostEqual(cw / ch, 2.0)
        self.assertEqual(rect, {'x': 70, 'y': 0, 'w': 60, 'h': 100})
        # Default seed centers on the canvas.
        self.assertEqual(seed, (100, 50))
        # Margin filled light (255); subject region keeps its value.
        self.assertEqual(canvas[50, 0], 255.0)
        self.assertEqual(canvas[50, 100], 120.0)

    def test_contain_remaps_explicit_seed_into_canvas(self):
        _, _, seed, _ = compose_canvas(self.lum, 2.0, seed=(10, 20), fit='contain')
        self.assertEqual(seed, (80, 20))   # x shifted by the left margin (70)

    def test_margin_fill_values(self):
        for fill, col0 in (('light', 255.0), ('dark', 0.0), ('mean', 120.0)):
            with self.subTest(fill=fill):
                canvas, _, _, _ = compose_canvas(self.lum, 2.0, margin_fill=fill)
                self.assertEqual(canvas[50, 0], col0)

    def test_cover_crops_to_aspect_without_margins(self):
        canvas, (cw, ch), _, rect = compose_canvas(self.lum, 2.0, fit='cover')
        self.assertEqual((cw, ch), (60, 30))
        self.assertAlmostEqual(cw / ch, 2.0)
        self.assertEqual(rect, {'x': 0, 'y': 0, 'w': 60, 'h': 30})
        self.assertEqual(canvas.shape, (30, 60))


class AssignLayersTests(unittest.TestCase):
    def test_depth_bands_by_normalized_t(self):
        cs = [_contour([[0, 0]], normalized_t=0.1),
              _contour([[0, 0]], normalized_t=0.9)]
        assign_layers(cs, 3, mode='depth')
        self.assertEqual([c['layer'] for c in cs], [0, 2])

    def test_tone_bands_dark_to_layer_zero(self):
        gray = np.zeros((10, 10), dtype=np.float32)
        gray[:, 5:] = 1.0                      # left dark, right light
        dark = _contour([[5, 1], [5, 2]])
        light = _contour([[5, 7], [5, 8]])
        assign_layers([dark, light], 2, mode='tone', gray=gray)
        self.assertEqual(dark['layer'], 0)
        self.assertEqual(light['layer'], 1)

    def test_single_color_all_layer_zero(self):
        cs = [_contour([[0, 0]], normalized_t=0.9)]
        assign_layers(cs, 1, mode='depth')
        self.assertEqual(cs[0]['layer'], 0)

    def test_default_palette_length(self):
        self.assertEqual(len(default_palette(3)), 3)
        self.assertEqual(default_palette(99), DEFAULT_PALETTE)


class LayeredExportTests(unittest.TestCase):
    def test_layered_emits_one_inkscape_layer_per_color(self):
        cs = [_contour([[0, 0], [1, 1]], layer=0),
              _contour([[2, 2], [3, 3]], layer=1)]
        svg = contours_to_svg_layered(cs, 10, 10, ['#111111', '#dddddd'])
        root = ElementTree.fromstring(svg)
        ink = '{http://www.inkscape.org/namespaces/inkscape}'
        layers = [g for g in root.iter('{http://www.w3.org/2000/svg}g')
                  if g.attrib.get(ink + 'groupmode') == 'layer']
        self.assertEqual(len(layers), 2)
        self.assertEqual({g.attrib['stroke'] for g in layers},
                         {'#111111', '#dddddd'})

    def test_physical_units_on_both_writers(self):
        cs = [_contour([[0, 0], [1, 1]], layer=0)]
        phys = {'w': 84, 'h': 42, 'units': 'in'}
        for svg in (contours_to_svg_string_fast(cs, 200, 100, phys=phys),
                    contours_to_svg_layered(cs, 200, 100, ['#000'], phys=phys)):
            root = ElementTree.fromstring(svg)
            self.assertEqual(root.attrib['width'], '84in')
            self.assertEqual(root.attrib['height'], '42in')
            self.assertEqual(root.attrib['viewBox'], '0 0 200 100')

    def test_default_fast_header_is_byte_stable(self):
        # The CORE single-ink path must not drift when phys is absent.
        cs = [_contour([[0, 0], [1, 1]])]
        svg = contours_to_svg_string_fast(cs, 320, 240)
        self.assertTrue(svg.startswith(
            '<svg xmlns="http://www.w3.org/2000/svg" '
            'width="320" height="240" viewBox="0 0 320 240">'))


class MuralEndpointTests(unittest.TestCase):
    def setUp(self):
        self.client = app.test_client()

    def _post(self, **fields):
        data = {'image': (image_bytes(size=(120, 160)), 'tiny.png')}
        data.update(fields)
        return self.client.post('/process', data=data,
                                content_type='multipart/form-data')

    def test_defaults_unchanged_core_regression(self):
        payload = self._post().get_json()
        self.assertIsNone(payload['subject_rect'])
        self.assertEqual(payload['color_mode'], 'off')
        self.assertIsNone(payload['palette'])
        root = ElementTree.fromstring(payload['svg'])
        # No physical units, no inkscape layers on the default path.
        self.assertEqual(root.attrib['width'], str(payload['img_width']))
        self.assertNotIn('inkscape', payload['svg'])

    def test_wide_canvas_widens_output_and_reports_subject_rect(self):
        payload = self._post(canvas_aspect='2:1', margin_fill='light').get_json()
        self.assertAlmostEqual(payload['img_width'] / payload['img_height'], 2.0,
                               delta=0.02)
        self.assertIsNotNone(payload['subject_rect'])
        self.assertEqual(payload['subject_rect']['w'], 120)

    def test_color_mode_emits_layers_and_palette(self):
        payload = self._post(color_mode='depth', n_colors='4').get_json()
        self.assertEqual(payload['color_mode'], 'depth')
        self.assertEqual(len(payload['palette']), 4)
        self.assertIn('inkscape:groupmode', payload['svg'])

    def test_physical_size_in_export(self):
        payload = self._post(phys_width='84', phys_height='42',
                             phys_units='in').get_json()
        root = ElementTree.fromstring(payload['svg'])
        self.assertEqual(root.attrib['width'], '84in')

    def test_bad_canvas_aspect_returns_400(self):
        resp = self._post(canvas_aspect='not-an-aspect')
        self.assertEqual(resp.status_code, 400)
        self.assertIn('canvas_aspect', resp.get_json()['error'])

    def test_oversized_grid_returns_400(self):
        # Temporarily shrink the budget so any real grid trips the guard cleanly
        # instead of allocating and OOMing.
        prev = app_module.MAX_GRID_PX
        app_module.MAX_GRID_PX = 5000
        try:
            resp = self._post(detail_px='400')
            self.assertEqual(resp.status_code, 400)
            self.assertIn('exceeds', resp.get_json()['error'])
        finally:
            app_module.MAX_GRID_PX = prev

    def test_pen_width_emits_constant_physical_stroke(self):
        payload = self._post(phys_width='84', phys_height='112',
                             phys_units='in', pen_mm='0.3').get_json()
        root = ElementTree.fromstring(payload['svg'])
        widths = {p.attrib['stroke-width']
                  for p in root.iter('{http://www.w3.org/2000/svg}path')}
        # One constant pen width (not the modulated/pixel-derived stroke).
        self.assertEqual(len(widths), 1)
        vb_w = payload['img_width']
        expected = round(0.3 / (84 * 25.4) * vb_w, 4)
        self.assertAlmostEqual(float(next(iter(widths))), expected, places=3)

    def test_simplify_reduces_point_count(self):
        base = self._post(phys_width='84', phys_height='112',
                          phys_units='in').get_json()
        thin = self._post(phys_width='84', phys_height='112',
                          phys_units='in', simplify_mm='2.0').get_json()
        self.assertLess(thin['stats']['total_points'],
                        base['stats']['total_points'])


class DecimateTests(unittest.TestCase):
    def test_rdp_collapses_collinear_keeps_corners(self):
        line = np.array([[0, i] for i in range(101)], dtype=np.float32)
        self.assertEqual(len(rdp_polyline(line, 0.5)), 2)
        corner = np.array([[0, 0], [0, 5], [3, 5], [3, 10]], dtype=np.float32)
        self.assertEqual(len(rdp_polyline(corner, 0.1)), 4)

    def test_rdp_endpoints_preserved(self):
        line = np.array([[0, i] for i in range(101)], dtype=np.float32)
        out = rdp_polyline(line, 0.5)
        np.testing.assert_array_equal(out[0], line[0])
        np.testing.assert_array_equal(out[-1], line[-1])

    def test_decimate_noop_at_zero_epsilon(self):
        cs = [_contour([[0, 0], [1, 1], [2, 2]])]
        self.assertIs(decimate_contours(cs, 0), cs)


class PenStrokeTests(unittest.TestCase):
    def test_pen_none_without_phys(self):
        self.assertIsNone(_pen_stroke_vb(0.3, None, 2400))
        self.assertIsNone(_pen_stroke_vb(None, {'w': 84, 'units': 'in'}, 2400))
        self.assertIsNone(_pen_stroke_vb(0.0, {'w': 84, 'units': 'in'}, 2400))

    def test_pen_round_trips_to_physical_mm(self):
        for units, factor in UNITS_TO_MM.items():
            phys = {'w': 100, 'units': units}
            vb = _pen_stroke_vb(0.5, phys, 2000)
            back_mm = vb / 2000 * 100 * factor
            self.assertAlmostEqual(back_mm, 0.5, places=3)


class CrosshatchUnitTests(unittest.TestCase):
    def test_pass_off_returns_empty(self):
        from engine.crosshatch import crosshatch_pass
        lum = np.full((40, 40), 120.0, dtype=np.float32)
        self.assertEqual(crosshatch_pass(lum, 20, 20, 0, threshold=0.5), [])
        self.assertEqual(crosshatch_pass(lum, 20, 20, 30, threshold=0.0), [])

    def test_rotated_field_matches_build_field_at_zero_angle(self):
        from engine.field import build_field, build_rotated_field
        lum = (np.mgrid[0:30, 0:30][1] * 8.0).astype(np.float32)
        a = build_field(lum, 12, 12, 0.8)
        b = build_rotated_field(lum, 12, 12, 0.8, 0.0)
        np.testing.assert_array_equal(a[0], b[0])
        self.assertEqual(a[1], b[1])
        self.assertEqual(a[2], b[2])

    def test_mask_dark_clips_to_dark_runs(self):
        from engine.crosshatch import mask_dark
        gray = np.ones((10, 20), dtype=np.float32)
        gray[:, :10] = 0.0                                  # left half dark
        crossing = _contour([[5, c] for c in range(20)])    # spans both halves
        inside = _contour([[5, c] for c in range(8)])       # fully in the dark half
        out = mask_dark([crossing, inside], gray, 0.5)
        self.assertTrue(out)
        for c in out:
            self.assertTrue(np.all(c['points'][:, 1] < 10))  # only dark-half points
            self.assertTrue(c.get('hatch'))

    def test_hatch_lands_only_in_dark_region(self):
        from engine.crosshatch import crosshatch_pass
        lum = np.full((60, 60), 255.0, dtype=np.float32)
        lum[:, :30] = 0.0                                   # left half dark
        hatch = crosshatch_pass(lum, 30, 30, 50, threshold=0.5, angle=45.0)
        self.assertTrue(hatch)
        for c in hatch:
            self.assertLess(c['points'][:, 1].max(), 31.0)


class CrosshatchEndpointTests(unittest.TestCase):
    def setUp(self):
        self.client = app.test_client()

    def _post(self, **fields):
        with EXAMPLE.open('rb') as f:
            data = {'image': (f, EXAMPLE.name)}
            data.update(fields)
            return self.client.post('/process', data=data,
                                    content_type='multipart/form-data')

    def test_off_is_byte_identical_to_baseline(self):
        base = self._post().get_json()['svg']
        off = self._post(crosshatch='off', hatch_levels='0',
                         hatch_threshold='0').get_json()['svg']
        self.assertEqual(base, off)

    def test_crosshatch_adds_paths(self):
        base = self._post().get_json()['stats']['paths']
        hatched = self._post(crosshatch='on', hatch_levels='40',
                             hatch_threshold='0.7').get_json()
        self.assertGreater(hatched['stats']['paths'], base)
        ElementTree.fromstring(hatched['svg'])


class SeparationUnitTests(unittest.TestCase):
    def test_rgb_to_cmyk_pure_colors(self):
        from engine.color import rgb_to_cmyk
        img = np.array([[[0, 255, 255], [0, 0, 0], [255, 255, 255]]],
                       dtype=np.float32)            # cyan, black, white
        c, m, y, k = rgb_to_cmyk(img)
        self.assertAlmostEqual(float(c[0, 0]), 1.0, places=3)   # cyan -> C
        self.assertAlmostEqual(float(m[0, 0]), 0.0, places=3)
        self.assertAlmostEqual(float(k[0, 1]), 1.0, places=3)   # black -> K
        self.assertAlmostEqual(float(k[0, 2]), 0.0, places=3)   # white -> no K

    def test_rotated_field_actually_rotates(self):
        from engine.field import build_rotated_field
        lum = (np.mgrid[0:40, 0:40][1] * 6.0).astype(np.float32)
        f0 = build_rotated_field(lum, 20, 20, 0.8, 0.0)[0]
        f45 = build_rotated_field(lum, 20, 20, 0.8, 45.0)[0]
        self.assertFalse(np.array_equal(f0, f45))    # rotation changed the field

    def test_cmyk_separation_emits_per_channel_layers(self):
        from engine.color import separate_channels
        rgb = np.zeros((60, 60, 3), dtype=np.float32)
        rgb[:, :30] = (0, 255, 255)                  # cyan left half
        rgb[:, 30:] = (0, 0, 0)                       # black right half
        lum = rgb.mean(axis=2).astype(np.float32)
        out = separate_channels(lum, rgb, 30, 30, 60, 0.8,
                                mode='cmyk', threshold=0.2)
        layers = {c['layer'] for c in out}
        self.assertIn(0, layers)                     # cyan channel
        self.assertIn(3, layers)                     # black channel

    def test_lum_separation_bands_into_tiers(self):
        from engine.color import separate_channels
        lum = np.tile(np.linspace(0, 255, 90, dtype=np.float32), (90, 1))  # gradient
        out = separate_channels(lum, None, 45, 45, 80, 0.8, mode='lum', n_colors=3)
        layers = {c['layer'] for c in out}
        self.assertTrue(layers.issubset({0, 1, 2}))
        self.assertGreaterEqual(len(layers), 2)      # genuinely separated

    def test_compose_rgb_canvas_registers_subject_and_whitens_margins(self):
        from engine.compose import compose_rgb_canvas
        rgb = np.zeros((20, 20, 3), dtype=np.float32)
        rgb[:] = (0, 255, 255)                        # all-cyan subject
        out = compose_rgb_canvas(rgb, 2.0, fit='contain')   # -> (20, 40, 3)
        self.assertEqual(out.shape, (20, 40, 3))
        np.testing.assert_array_equal(out[:, 0], np.full((20, 3), 255.0))   # white margin
        np.testing.assert_array_equal(                                      # subject cyan
            out[:, 20], np.tile(np.array([0, 255, 255], np.float32), (20, 1)))


class SeparationEndpointTests(unittest.TestCase):
    def setUp(self):
        self.client = app.test_client()

    def _post(self, **fields):
        with EXAMPLE.open('rb') as f:
            data = {'image': (f, EXAMPLE.name)}
            data.update(fields)
            return self.client.post('/process', data=data,
                                    content_type='multipart/form-data')

    def test_cmyk_reported_palette_matches_pens_drawn(self):
        payload = self._post(color_mode='cmyk').get_json()
        self.assertEqual(payload['color_mode'], 'cmyk')
        n_layers = payload['svg'].count('inkscape:label="ink-')
        self.assertGreaterEqual(n_layers, 1)
        self.assertLessEqual(n_layers, 4)
        # #2: report exactly the pens that drew, not a fixed 4.
        self.assertEqual(len(payload['palette']), n_layers)
        ElementTree.fromstring(payload['svg'])

    def test_grayscale_cmyk_reports_single_pen(self):
        data = {'image': (image_bytes(size=(64, 48), color=(120, 120, 120)), 'g.png'),
                'color_mode': 'cmyk'}
        payload = self.client.post('/process', data=data,
                                   content_type='multipart/form-data').get_json()
        # C=M=Y=0 for gray, so only the K pen draws.
        self.assertEqual(len(payload['palette']), 1)
        self.assertEqual(payload['svg'].count('inkscape:label="ink-'), 1)

    def test_crosshatch_under_cmyk_tags_dark_pen(self):
        payload = self._post(color_mode='cmyk', crosshatch='on',
                             hatch_levels='30', hatch_threshold='0.6').get_json()
        ElementTree.fromstring(payload['svg'])            # valid, no crash
        self.assertIn('inkscape:label="ink-3"', payload['svg'])   # hatch -> K pen

    def test_off_default_is_single_ink(self):
        payload = self._post().get_json()
        self.assertIsNone(payload['palette'])
        self.assertNotIn('inkscape', payload['svg'])


class OptimizeUnitTests(unittest.TestCase):
    def test_all_default_is_identity(self):
        from engine.optimize import optimize_contours
        cs = [_contour([[0, 0], [1, 1], [2, 2]])]
        self.assertIs(optimize_contours(cs), cs)

    def test_drop_short_removes_stubs(self):
        from engine.optimize import drop_short
        long_path = _contour([[0, c] for c in range(20)])      # arclength 19
        stub = _contour([[0, 0], [0, 1]])                       # arclength 1
        out = drop_short([long_path, stub], 5.0)
        self.assertEqual(len(out), 1)
        self.assertIs(out[0], long_path)

    def test_merge_joins_within_gap_only(self):
        from engine.optimize import merge_chains
        a = _contour([[0, 0], [0, 10]])
        b = _contour([[0, 10], [0, 20]])           # touches a's tail
        far = _contour([[100, 100], [100, 110]])   # nowhere near
        out = merge_chains([a, b, far], 0.5)
        self.assertEqual(len(out), 2)              # a+b merged, far stays
        # a(2 pts) + b's far endpoint = 3 pts, with the coincident join point
        # dropped so there is no zero-length seam.
        merged = max(out, key=lambda c: len(c['points']))
        self.assertEqual(len(merged['points']), 3)
        seg_lengths = np.linalg.norm(np.diff(merged['points'], axis=0), axis=1)
        self.assertTrue(np.all(seg_lengths > 0))    # no zero-length pen dwell

    def test_merge_never_crosses_layers(self):
        from engine.optimize import merge_chains
        a = _contour([[0, 0], [0, 10]], layer=0)
        b = _contour([[0, 10], [0, 20]], layer=1)  # same endpoint, different pen
        out = merge_chains([a, b], 0.5)
        self.assertEqual(len(out), 2)              # not joined across layers

    def test_reorder_reduces_pen_up_travel(self):
        from engine.optimize import reorder_nearest, _tour_cost
        p0 = _contour([[0, 0], [0, 1]])
        p1 = _contour([[0, 40], [0, 41]])
        p2 = _contour([[0, 20], [0, 21]])
        original = [p0, p1, p2]                     # 0 -> 40 -> 20: long zig-zag
        out = reorder_nearest(original)
        self.assertLess(_tour_cost(out), _tour_cost(original))

    def test_two_opt_never_increases_travel(self):
        from engine.optimize import two_opt, _tour_cost
        paths = [_contour([[0, x], [0, x + 1]]) for x in (0, 50, 10, 40, 20, 30)]
        before = _tour_cost(paths)
        out = two_opt(paths, 4)
        self.assertLessEqual(_tour_cost(out), before + 1e-6)


class OptimizeEndpointTests(unittest.TestCase):
    def setUp(self):
        self.client = app.test_client()

    def _post(self, **fields):
        with EXAMPLE.open('rb') as f:
            data = {'image': (f, EXAMPLE.name)}
            data.update(fields)
            return self.client.post('/process', data=data,
                                    content_type='multipart/form-data')

    def test_off_params_are_byte_identical_to_baseline(self):
        base = self._post().get_json()['svg']
        off = self._post(opt_merge_gap='0', opt_min_seg='0',
                         opt_two_opt='0', opt_reorder='off').get_json()['svg']
        self.assertEqual(base, off)

    def test_merge_reduces_path_count_and_stays_valid(self):
        base = self._post().get_json()
        merged = self._post(opt_merge_gap='3').get_json()
        self.assertLessEqual(merged['stats']['paths'], base['stats']['paths'])
        ElementTree.fromstring(merged['svg'])     # still well-formed SVG
        self.assertEqual(
            merged['stats']['segments'],
            max(merged['stats']['total_points'] - merged['stats']['paths'], 0))


def _neighbor_coherence(tx, ty):
    """Mean |t(x)·t(right-neighbour)| — higher = smoother/more coherent field."""
    dot = np.abs(tx[:, :-1] * tx[:, 1:] + ty[:, :-1] * ty[:, 1:])
    return float(dot.mean())


class ETFFlowTests(unittest.TestCase):
    """Edge-Tangent-Flow coherence smoothing of the parked flow tangent field."""

    def setUp(self):
        ys, xs = np.mgrid[0:48, 0:48].astype(np.float32)
        ang = 0.6 * np.sin(xs / 3.0) + 0.6 * np.cos(ys / 4.0) + 0.3 * np.sin(xs + ys)
        self.tx = np.cos(ang).astype(np.float32)
        self.ty = np.sin(ang).astype(np.float32)
        self.mag = (0.5 + 0.5 * np.sin(xs / 5.0)).astype(np.float32)

    def test_etf_identity_when_off(self):
        from engine.flow import etf_smooth
        ox, oy = etf_smooth(self.tx, self.ty, self.mag, 3.0, 0)
        self.assertIs(ox, self.tx)
        self.assertIs(oy, self.ty)
        ox, oy = etf_smooth(self.tx, self.ty, self.mag, 0.0, 3)
        self.assertIs(ox, self.tx)

    def test_etf_increases_coherence_and_stays_unit_norm(self):
        from engine.flow import etf_smooth
        before = _neighbor_coherence(self.tx, self.ty)
        ox, oy = etf_smooth(self.tx, self.ty, self.mag, 3.0, 2)
        after = _neighbor_coherence(ox, oy)
        self.assertGreater(after, before)
        self.assertTrue(np.all(np.isfinite(ox)) and np.all(np.isfinite(oy)))
        self.assertTrue(np.allclose(np.hypot(ox, oy), 1.0, atol=1e-3))

    def test_tangent_field_unchanged_when_flow_etf_zero(self):
        import engine.flow as eflow
        lum = (np.mgrid[0:40, 0:40][1] * 6.0).astype(np.float32)
        base = eflow._tangent_field(lum, 3.0)
        saved = eflow.FLOW_ETF
        try:
            eflow.FLOW_ETF = 0.0
            again = eflow._tangent_field(lum, 3.0)
        finally:
            eflow.FLOW_ETF = saved
        for a, b in zip(base, again):
            np.testing.assert_array_equal(a, b)

    def test_trace_flow_lines_with_etf_is_deterministic(self):
        import engine.flow as eflow
        lum = (np.mgrid[0:60, 0:60][0] * 4.0).astype(np.float32)
        saved = (eflow.FLOW_ETF, eflow.FLOW_ETF_ITERS)
        try:
            eflow.FLOW_ETF, eflow.FLOW_ETF_ITERS = 0.6, 2.0
            c1, s1 = eflow.trace_flow_lines(lum, 30, 30, 80, 0.8)
            c2, s2 = eflow.trace_flow_lines(lum, 30, 30, 80, 0.8)
        finally:
            eflow.FLOW_ETF, eflow.FLOW_ETF_ITERS = saved
        self.assertEqual(s1['paths'], s2['paths'])
        self.assertEqual(s1['total_points'], s2['total_points'])
        self.assertGreater(s1['paths'], 0)
        for c in c1:
            self.assertEqual(c['points'].shape[1], 2)


class ETFConfigEndpointTests(unittest.TestCase):
    def test_config_exposes_flow_etf_knobs_defaulting_off(self):
        client = app.test_client()
        payload = client.get('/config').get_json()
        flow = {k['field']: k for k in payload['knobs']['flow']}
        for name in ('flow_etf', 'flow_etf_radius', 'flow_etf_iters'):
            self.assertIn(name, flow)
        self.assertEqual(flow['flow_etf']['default'], 0.0)


class HealthzAccessLogFilterTests(unittest.TestCase):
    """The filter mutes the health poll's NOISE, not its failures."""

    def setUp(self):
        self.filt = app_module._SuppressHealthzAccessLog()

    def record(self, request_line, code='200'):
        # werkzeug's own shape: '"%s" %s %s' % (request, code, size).
        return logging.LogRecord(
            'werkzeug', logging.INFO, __file__, 0,
            '127.0.0.1 - - [now] "%s" %s %s',
            (request_line, code, '-'), None,
        )

    def test_successful_health_check_is_dropped(self):
        rec = self.record(f'GET {app_module.HEALTH_PATH} HTTP/1.1', '200')
        self.assertFalse(self.filt.filter(rec))

    def test_failing_health_check_is_kept(self):
        for code in ('500', '404', '503'):
            with self.subTest(code=code):
                rec = self.record(f'GET {app_module.HEALTH_PATH} HTTP/1.1', code)
                self.assertTrue(self.filt.filter(rec))

    def test_other_requests_are_kept(self):
        rec = self.record('POST /process HTTP/1.1', '200')
        self.assertTrue(self.filt.filter(rec))

    def test_health_path_in_a_query_string_cannot_suppress_a_request(self):
        rec = self.record(
            f'GET /process?next={app_module.HEALTH_PATH} HTTP/1.1', '200')
        self.assertTrue(self.filt.filter(rec))

    def test_health_path_as_a_prefix_of_another_route_is_kept(self):
        rec = self.record(f'GET {app_module.HEALTH_PATH}-detail HTTP/1.1', '200')
        self.assertTrue(self.filt.filter(rec))

    def test_query_string_on_the_health_path_is_still_dropped(self):
        rec = self.record(f'GET {app_module.HEALTH_PATH}?src=pm2 HTTP/1.1', '200')
        self.assertFalse(self.filt.filter(rec))

    def test_non_access_records_pass_through_untouched(self):
        for msg, args in (('plain startup banner', ()),
                          ('%s failed', ('thing',)),
                          (f'error near {app_module.HEALTH_PATH}', ())):
            with self.subTest(msg=msg):
                rec = logging.LogRecord(
                    'werkzeug', logging.ERROR, __file__, 0, msg, args, None)
                self.assertTrue(self.filt.filter(rec))

    def test_importing_app_does_not_touch_the_global_werkzeug_logger(self):
        # _configure_logging() is called from __main__ only; importing app.py
        # (this suite, a WSGI entry point) must leave the shared logger alone.
        log = logging.getLogger('werkzeug')
        self.assertFalse(
            any(isinstance(f, app_module._SuppressHealthzAccessLog)
                for f in log.filters))

    def test_health_route_is_registered_at_the_shared_constant(self):
        rules = {r.rule for r in app.url_map.iter_rules()}
        self.assertIn(app_module.HEALTH_PATH, rules)
        from unittest.mock import patch
        with patch.dict(app_module.os.environ, {"ARMITAGE_RELEASE_SHA": "a" * 40}):
            response = app.test_client().get(app_module.HEALTH_PATH)
            self.assertEqual(response.headers["X-Armitage-Service"], "wavefront")
            self.assertEqual(response.headers["X-Armitage-Revision"], "a" * 40)
        self.assertEqual(
            app.test_client().get(app_module.HEALTH_PATH).get_json(), {'ok': True})


if __name__ == '__main__':
    unittest.main()
