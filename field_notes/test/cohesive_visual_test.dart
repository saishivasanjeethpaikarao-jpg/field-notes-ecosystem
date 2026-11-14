import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:field_notes/main.dart' show buildFieldNotesTheme;
import 'package:field_notes/note.dart';
import 'package:field_notes/review_screen.dart';
import 'package:field_notes/permission_setup.dart';
import 'audio_playback_test.dart' show makeWavBytes;

void main(){
  setUp(()async{
    for(final name in ['NotoSans','NotoSansTelugu','NotoSansDevanagari']){final f=FontLoader(name)..addFont(File('assets/fonts/$name-Regular.ttf').readAsBytes().then((b)=>b.buffer.asByteData()));await f.load();}
    final root=Platform.environment['FLUTTER_ROOT']??'/tmp/flutter';final f=FontLoader('MaterialIcons')..addFont(File('$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf').readAsBytes().then((b)=>b.buffer.asByteData()));await f.load();
  });
  Future<void> capture(WidgetTester t,GlobalKey key,String name)async{
    if(Platform.environment['FIELD_NOTES_CAPTURE']!='1')return;
    await t.runAsync(()async{final img=await(key.currentContext!.findRenderObject() as RenderRepaintBoundary).toImage(pixelRatio:3);final b=await img.toByteData(format:ui.ImageByteFormat.png);File('/downloads/$name.png').writeAsBytesSync(b!.buffer.asUint8List());img.dispose();});
  }
  testWidgets('one note joins notes audio conversation and named place without a second provider',(t)async{
    t.view.physicalSize=const Size(1080,2400);t.view.devicePixelRatio=3;addTearDown(t.view.reset);
    final d=Directory.systemTemp.createTempSync('cohesive-visual');addTearDown(()=>d.deleteSync(recursive:true));final wav=File('${d.path}/note.wav')..writeAsBytesSync(makeWavBytes(seconds:10));
    final n=Note(id:'fixture',createdAt:DateTime(2026,11,14,9),type:'Field Visit',audioPath:wav.path,durationSec:10,noteTitle:'Cotton field visit',findings:'Two patches need another look.',observations:'Leaf marks photographed.',followUps:'Confirm the next visit with the team.',transcript:'రైతు नमस्ते Hello',originalTranscript:'రైతు नमस्ते Hello',transcriptionEngine:'whisper-large-v3-turbo',transcriptionProvider:'cloud',location:FieldLocation(latitude:17,longitude:78,accuracyMeters:100,measuredAt:DateTime(2026,11,14,9),savedAt:DateTime(2026,11,14,9),resolvedPlace:'Sample village, Mandal, District'))
      ..timedTranscript='00:00:00.000 --> 00:00:02.000\nరైతు\n\n00:00:02.000 --> 00:00:04.000\nनमस्ते\n\n00:00:04.000 --> 00:00:06.000\nHello\n'
      ..speakerSpans=[const SpeakerSpan(start:0,end:2,speaker:1),const SpeakerSpan(start:2,end:4,speaker:2),const SpeakerSpan(start:4,end:6,speaker:null,overlap:true)];
    final key=GlobalKey();await t.pumpWidget(RepaintBoundary(key:key,child:MaterialApp(debugShowCheckedModeBanner:false,theme:buildFieldNotesTheme(fontFamily:'NotoSans'),home:ReviewScreen(note:n,canTranscribe:false,onSaved:()async{},debugDisablePlayback:true,onExport:(){},onDelete:()async=>false))));await t.pumpAndSettle();expect(t.takeException(),isNull);await capture(t,key,'field-notes-cohesive-note-top');
    await t.scrollUntilVisible(find.text('Conversation'),100,scrollable:find.byType(Scrollable).first);await t.pumpAndSettle();await capture(t,key,'field-notes-cohesive-conversation');expect(find.text('Person 1'),findsOneWidget);
    await t.scrollUntilVisible(find.text('Photos & place'),-150,scrollable:find.byType(Scrollable).first);await t.tap(find.text('Photos & place'));await t.pumpAndSettle();await capture(t,key,'field-notes-cohesive-named-place');expect(find.text('Sample village, Mandal, District'),findsOneWidget);expect(t.takeException(),isNull);
  });
  testWidgets('first open permission explanation is optional and readable',(t)async{
    t.view.physicalSize=const Size(1080,2400);t.view.devicePixelRatio=3;addTearDown(t.view.reset);final key=GlobalKey();await t.pumpWidget(RepaintBoundary(key:key,child:MaterialApp(debugShowCheckedModeBanner:false,theme:buildFieldNotesTheme(fontFamily:'NotoSans'),home:const PermissionSetupPage())));await t.pumpAndSettle();await capture(t,key,'field-notes-permissions-setup');expect(find.text('Not now'),findsOneWidget);expect(t.takeException(),isNull);
  });
}
