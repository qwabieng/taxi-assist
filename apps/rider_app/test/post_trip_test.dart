import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:taxi_assist_rider/features/trip/models/trip.dart';
import 'package:taxi_assist_rider/features/trip/models/trip_driver_details.dart';
import 'package:taxi_assist_rider/features/trip/models/trip_status.dart';
import 'package:taxi_assist_rider/features/trip/post_trip_screen.dart';
import 'package:taxi_assist_rider/features/trip/trip_service.dart';

const _completedTrip = Trip(
  tripId: 'trip-complete-1',
  status: TripStatus.completed,
  estimatedFare: 120,
  finalFare: 125.50,
  paymentMethod: 'CASH',
);

class _FakeTripService extends TripService {
  _FakeTripService(super.ref);

  Map<String, dynamic>? lastRating;

  @override
  Future<TripDriverDetails?> fetchTripDriver(String tripId) async => null;

  @override
  Future<void> rateCompletedTrip({
    required String tripId,
    required int rating,
    required String comment,
    double? tipAmount,
  }) async {
    lastRating = {
      'tripId': tripId,
      'rating': rating,
      'comment': comment,
      'tipAmount': tipAmount,
    };
  }
}

Widget _host(Widget child, {List<Override> overrides = const []}) {
  // In the app the screen is the body of the home Scaffold.
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: Scaffold(body: child)),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // Toasts go through a platform channel that does not exist in widget tests.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('PonnamKarthik/fluttertoast'),
      (call) async => true,
    );
  });

  group('PostTripScreen', () {
    testWidgets('shows fare and rating controls', (tester) async {
      await tester.pumpWidget(_host(
        const PostTripScreen(trip: _completedTrip),
        overrides: [tripServiceProvider.overrideWith((ref) => _FakeTripService(ref))],
      ));
      await tester.pump();

      expect(find.text('Rate your driver'), findsOneWidget);
      expect(find.textContaining('Fare: R'), findsOneWidget);
      expect(find.text('Comment (optional)'), findsOneWidget);
      expect(find.text('Submit rating'), findsOneWidget);
      expect(find.byIcon(Icons.star_rounded), findsNWidgets(5));
    });

    testWidgets('submits rating via TripService', (tester) async {
      late _FakeTripService fake;

      await tester.pumpWidget(_host(
        const PostTripScreen(trip: _completedTrip),
        overrides: [
          tripServiceProvider.overrideWith((ref) {
            fake = _FakeTripService(ref);
            return fake;
          }),
        ],
      ));
      await tester.pump();

      await tester.enterText(
        find.widgetWithText(TextField, 'Comment (optional)'),
        'Great driver',
      );
      final submit = find.text('Submit rating');
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pumpAndSettle();

      expect(fake.lastRating?['tripId'], 'trip-complete-1');
      expect(fake.lastRating?['rating'], 5);
      expect(fake.lastRating?['comment'], 'Great driver');
      expect(find.text('Thanks!'), findsOneWidget);
    });
  });
}
