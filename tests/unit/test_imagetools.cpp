/*
 * Copyright (C) 2026 Herman van Hazendonk <github.com@herrie.org>
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; version 3.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */

#include <gtest/gtest.h>

#include <QBuffer>
#include <QCoreApplication>
#include <QElapsedTimer>
#include <QFile>
#include <QImage>
#include <QImageReader>
#include <QTemporaryDir>
#include <QThreadPool>

#include <libexif/exif-data.h>

#include <cstdlib>
#include <cstring>

#include "imagetools.h"
#include "jpegexif.h"

/* A photo with a camera's EXIF block, as the HAL writes one: a red left half
 * and a blue right half, so a crop shows whether it took the middle. */
static QString writePhoto(const QTemporaryDir &dir, const char *name)
{
    QImage image(400, 300, QImage::Format_RGB32);
    image.fill(Qt::blue);
    for (int y = 0; y < 300; ++y)
        for (int x = 0; x < 200; ++x)
            image.setPixel(x, y, qRgb(255, 0, 0));
    const QString path = dir.filePath(QString::fromLatin1(name));
    image.save(path, "JPEG", 95);

    QFile f(path);
    if (!f.open(QIODevice::ReadOnly))
        return QString();
    const QByteArray tagged = JpegExif::withExifSegment(f.readAll(),
                                                        JpegExif::edited(QByteArray(), nullptr, 1));
    f.close();
    if (!f.open(QIODevice::WriteOnly | QIODevice::Truncate) || f.write(tagged) != tagged.size())
        return QString();
    return path;
}

static QByteArray readAll(const QString &path)
{
    QFile f(path);
    return f.open(QIODevice::ReadOnly) ? f.readAll() : QByteArray();
}

TEST(ImageTools, TurnsAndTags)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "a.jpg");
    QString error;
    ASSERT_TRUE(ImageTools::processFile(path, { { "rotation", 90 }, { "latitude", 52.37 },
                                                { "longitude", 4.89 }, { "altitude", 2.0 } }, &error))
        << error.toStdString();

    QImageReader reader(path);
    reader.setAutoTransform(true);
    // Shown turned: 300 wide, 400 tall.
    EXPECT_EQ(reader.read().size(), QSize(300, 400));

    const QByteArray exif = JpegExif::exifSegment(readAll(path));
    ExifData *d = exif_data_new_from_data(reinterpret_cast<const unsigned char *>(exif.constData()),
                                          static_cast<unsigned int>(exif.size()));
    ASSERT_NE(d, nullptr);
    EXPECT_NE(exif_content_get_entry(d->ifd[EXIF_IFD_GPS], static_cast<ExifTag>(EXIF_TAG_GPS_LATITUDE)), nullptr);
    exif_data_unref(d);
}

/* The exposure the camera applied goes in, even with nothing else to do. */
TEST(ImageTools, WritesTheAppliedExposure)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "e.jpg");
    QString error;
    ASSERT_TRUE(ImageTools::processFile(path, { { "exposureBias", -1.5 } }, &error)) << error.toStdString();

    const QByteArray exif = JpegExif::exifSegment(readAll(path));
    ExifData *d = exif_data_new_from_data(reinterpret_cast<const unsigned char *>(exif.constData()),
                                          static_cast<unsigned int>(exif.size()));
    ASSERT_NE(d, nullptr);
    const ExifEntry *e = exif_content_get_entry(d->ifd[EXIF_IFD_EXIF], EXIF_TAG_EXPOSURE_BIAS_VALUE);
    ASSERT_NE(e, nullptr);
    const ExifSRational r = exif_get_srational(e->data, exif_data_get_byte_order(d));
    EXPECT_EQ(r.numerator, -150);
    EXPECT_EQ(r.denominator, 100);
    exif_data_unref(d);
}

TEST(ImageTools, CropsTheMiddleAndKeepsTheExif)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "b.jpg");
    QString error;
    ASSERT_TRUE(ImageTools::processFile(path, { { "zoom", 2.0 }, { "rotation", 180 } }, &error))
        << error.toStdString();

    QImageReader reader(path);
    reader.setAutoTransform(false);
    const QImage image = reader.read();
    ASSERT_EQ(image.size(), QSize(200, 150));
    // The middle of a red|blue picture: red on the left, blue on the right.
    EXPECT_GT(qRed(image.pixel(20, 75)), 200);
    EXPECT_GT(qBlue(image.pixel(180, 75)), 200);
    EXPECT_FALSE(JpegExif::exifSegment(readAll(path)).isEmpty());
}

static QSize exifPixelSize(const QString &path, bool *hasThumbnail)
{
    const QByteArray exif = JpegExif::exifSegment(readAll(path));
    ExifData *d = exif_data_new_from_data(reinterpret_cast<const unsigned char *>(exif.constData()),
                                          static_cast<unsigned int>(exif.size()));
    if (!d)
        return QSize();
    const ExifByteOrder order = exif_data_get_byte_order(d);
    const ExifEntry *x = exif_content_get_entry(d->ifd[EXIF_IFD_EXIF], EXIF_TAG_PIXEL_X_DIMENSION);
    const ExifEntry *y = exif_content_get_entry(d->ifd[EXIF_IFD_EXIF], EXIF_TAG_PIXEL_Y_DIMENSION);
    const QSize size = x && y ? QSize(int(exif_get_long(x->data, order)), int(exif_get_long(y->data, order)))
                              : QSize();
    *hasThumbnail = d->data && d->size > 0;
    exif_data_unref(d);
    return size;
}

/* A thumbnail as a HAL embeds one, and the size it gives, for the whole picture. */
static void addHalExif(const QString &path)
{
    QByteArray exif = JpegExif::exifSegment(readAll(path));
    ExifData *d = exif_data_new_from_data(reinterpret_cast<const unsigned char *>(exif.constData()),
                                          static_cast<unsigned int>(exif.size()));
    ASSERT_NE(d, nullptr);
    QImage thumb(160, 120, QImage::Format_RGB32);
    thumb.fill(Qt::green);
    QBuffer buf;
    buf.open(QIODevice::WriteOnly);
    thumb.save(&buf, "JPEG");
    d->data = static_cast<unsigned char *>(std::malloc(size_t(buf.data().size())));
    ASSERT_NE(d->data, nullptr);
    std::memcpy(d->data, buf.data().constData(), size_t(buf.data().size()));
    d->size = static_cast<unsigned int>(buf.data().size());
    unsigned char *out = nullptr;
    unsigned int outSize = 0;
    exif_data_save_data(d, &out, &outSize);
    exif_data_unref(d);
    const QByteArray tagged = JpegExif::withExifSegment(readAll(path),
                                                        QByteArray(reinterpret_cast<const char *>(out), qsizetype(outSize)));
    std::free(out);
    QFile f(path);
    ASSERT_TRUE(f.open(QIODevice::WriteOnly | QIODevice::Truncate));
    ASSERT_EQ(f.write(tagged), tagged.size());
}

TEST(ImageTools, KeptSize)
{
    // A 4:3 picture, either way round, cut to a square, kept 4:3, cut to 16:9.
    EXPECT_EQ(ImageTools::keptSize(QSize(4672, 3504), 1.0, 1.0), QSize(3504, 3504));
    EXPECT_EQ(ImageTools::keptSize(QSize(3504, 4672), 1.0, 1.0), QSize(3504, 3504));
    EXPECT_EQ(ImageTools::keptSize(QSize(4672, 3504), 1.0, 4.0 / 3.0), QSize(4672, 3504));
    EXPECT_EQ(ImageTools::keptSize(QSize(4000, 3000), 1.0, 16.0 / 9.0), QSize(4000, 2250));
    // A 16:9 picture asked for 4:3 loses width, never gains height.
    EXPECT_EQ(ImageTools::keptSize(QSize(1920, 1080), 1.0, 4.0 / 3.0), QSize(1440, 1080));
    EXPECT_EQ(ImageTools::keptSize(QSize(1080, 1920), 1.0, 4.0 / 3.0), QSize(1080, 1440));
    // Zoom first, then the shape; no shape is the zoom alone.
    EXPECT_EQ(ImageTools::keptSize(QSize(400, 300), 2.0, 1.0), QSize(150, 150));
    EXPECT_EQ(ImageTools::keptSize(QSize(400, 300), 2.0, 0.0), QSize(200, 150));
    EXPECT_EQ(ImageTools::keptSize(QSize(400, 300), 1.0, 0.0), QSize(400, 300));
}

TEST(ImageTools, CutsToASquareAndSaysSoInTheExif)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "s.jpg");
    addHalExif(path);
    bool thumbnail = false;
    exifPixelSize(path, &thumbnail);
    ASSERT_TRUE(thumbnail);

    QString error;
    ASSERT_TRUE(ImageTools::processFile(path, { { "aspect", 1.0 }, { "rotation", 90 } }, &error))
        << error.toStdString();

    QImageReader reader(path);
    reader.setAutoTransform(false);
    const QImage image = reader.read();
    ASSERT_EQ(image.size(), QSize(300, 300));
    // The middle of a red|blue picture: red on the left, blue on the right.
    EXPECT_GT(qRed(image.pixel(20, 150)), 200);
    EXPECT_GT(qBlue(image.pixel(280, 150)), 200);
    EXPECT_EQ(exifPixelSize(path, &thumbnail), QSize(300, 300));
    // The HAL's thumbnail showed the whole picture: gone.
    EXPECT_FALSE(thumbnail);
}

/* A shape the picture already has leaves it as it was, thumbnail and all. */
TEST(ImageTools, LeavesAPictureOfThatShapeAlone)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "k.jpg");
    addHalExif(path);
    const QByteArray before = readAll(path);
    QString error;
    ASSERT_TRUE(ImageTools::processFile(path, { { "aspect", 4.0 / 3.0 } }, &error)) << error.toStdString();
    EXPECT_EQ(readAll(path), before);
}

TEST(ImageTools, RefusesNonsense)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "c.jpg");
    const QByteArray before = readAll(path);
    QString error;
    EXPECT_FALSE(ImageTools::processFile(path, { { "latitude", 123.0 }, { "longitude", 4.0 } }, &error));
    EXPECT_FALSE(ImageTools::processFile(dir.filePath("missing.jpg"), { { "rotation", 90 } }, &error));
    // A shape narrower than it is long the wrong way round, or none at all.
    EXPECT_FALSE(ImageTools::processFile(path, { { "aspect", 0.5 } }, &error));
    EXPECT_FALSE(ImageTools::processFile(path, { { "aspect", qQNaN() } }, &error));
    // A refused photo is left exactly as it was.
    EXPECT_EQ(readAll(path), before);

    const QString text = dir.filePath("d.jpg");
    QFile f(text);
    ASSERT_TRUE(f.open(QIODevice::WriteOnly));
    f.write("not a picture");
    f.close();
    EXPECT_FALSE(ImageTools::processFile(text, { { "rotation", 90 } }, &error));
    EXPECT_EQ(readAll(text), QByteArray("not a picture"));
}

TEST(ImageTools, ReportsBackOnTheGuiThread)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "e.jpg");
    ImageTools tools;
    QString done;
    bool ok = false;
    QObject::connect(&tools, &ImageTools::finished, &tools,
                     [&](const QString &p, bool success, const QString &) { done = p; ok = success; });
    tools.process(path, { { "rotation", 270 } });
    QElapsedTimer t;
    t.start();
    while (done.isEmpty() && t.elapsed() < 5000)
        QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
    EXPECT_EQ(done, path);
    EXPECT_TRUE(ok);
}

TEST(ImageTools, DeletedWhileWorking)
{
    QTemporaryDir dir;
    const QString path = writePhoto(dir, "f.jpg");
    auto *tools = new ImageTools;
    tools->process(path, { { "zoom", 1.5 } });
    delete tools;
    QThreadPool::globalInstance()->waitForDone();
    QCoreApplication::processEvents();
    SUCCEED();
}
